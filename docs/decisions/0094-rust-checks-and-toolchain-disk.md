# 0094. Rust checks in the local gate and Linux CI, and the Rust toolchain on a sticky disk

- Status: Superseded by 0218 (the toolchain disk; the Rust checks stand)
- Date: 2026-11-30

## Context

#435 (rescoped for [0086](0086-local-checks-gate-merges.md)) asked for the Rust checks to run in the local gate (`bun scripts/validate.ts`), in the release `verify` job, in the daily backstop and in dispatched pull request runs, on Linux x64 only. It also asked that the `rust` toolchain and the `cargo_crates` store not be downloaded on every CI run, and that the cost of rebuilding a changed crate be measured ([0083](0083-rust-in-sindri.md), decision 1).

The Rust rules (#430, #431) tag `rust_test`, `rust_clippy`, the `fmt-check` targets and `//:cargo-lock` `ci=affected`, and the local suite and `reusable-ci.yaml` select checks by tag. The selection therefore already covered Rust: with a `.rs` change, `--affected` picks that crate's checks and its dependents', and a `Cargo.lock` change picks every Rust check. `sindri sync` creates `rust_test` and `rust_clippy` targets without tags (#433), though, and an untagged check never runs anywhere.

Every CI job starts with an empty `.sindri/`. The first Rust action that executes downloads and extracts the `rust` toolchain (about 150 MB compressed, 790 MB extracted on darwin), the `zig` toolchain it links with (54 MB, 420 MB) and the crate store. A job whose Rust targets are all Draupnir hits downloads nothing.

### Measurements

Darwin arm64 (8 cores), no remote cache, the 14 Rust check actions of `libs/rust/*` and `//:cargo-lock`:

| Run | Wall time | Actions |
| --- | --- | --- |
| Cold (empty `.sindri/`, toolchains and crates installed) | 90 s | 14 executed |
| Warm, unchanged | 3.1 s | 14 action-cache hits |
| Warm, `library-fixture/src/lib.rs` changed | 29 s | 7 executed (its test, clippy and fmt-check, and binary-fixture's binary, test and clippy) |
| Warm, `binary-fixture/src/main.rs` changed | 19 s | 5 executed |
| Warm, change reverted | 3.7 s | 14 hits |

Installing the Rust toolchain took about 14 s of the cold run (`//:rust-toolchain`, which does nothing else, took 14.6 s). The changed actions run in parallel and each one recompiles every crates.io dependency, so Cargo reported 15 s for each of binary-fixture's three actions, against 3.5 s for one plain `cargo test --no-run` with a cold `target/`.

Within one action, outside Sindri with the same toolchain, crate store and `zig cc` linker wrapper (`binary-fixture` test build): 8.8 s with a cold `target/` and a cold Zig cache, 5.1 s when only the crate changed but the Zig cache was empty (as in every action), 0.3 s when the Zig cache was warm too. So the dependencies cost about 3.5 s, `zig cc` building its runtime libraries for a fresh `ZIG_GLOBAL_CACHE_DIR` about 5 s, and the changed crate itself 0.3 s.

Linux x64 (Blacksmith, 4 vCPU), from dispatched runs on the Rust rule branches: Cargo reported 9 to 23 s per action with five to eight Rust actions in parallel (runs 46558743822 and 46562909650), and their execute phases took 25 to 37 s for five to seven executed actions, toolchain install included. With Draupnir warm, a later run of the same targets was all remote hits (run 46564875292: 40 of 41 actions).

## Decision

- **Selection is unchanged.** The local gate and the three CI paths keep selecting by tag; this record adds no Rust step to `scripts/validate.ts` or the workflows. `//:test-rust-ci-tags` (`ci=always`, `scripts/rust-ci-tags.ts`) fails when a `rust_test`, `rust_clippy`, `cargo_lockfile` or `rust_fmt` with `check #true` has no `ci=` tag, so a crate added by `sindri sync` cannot fall out of the gate.
- **A Rust toolchain disk.** `reusable-ci.yaml` mounts a Blacksmith sticky disk through `.github/actions/rust-cache` before the first check, read-only, and links each tree on it into `.sindri/toolchains/<digest>` as [0062](0062-sindri-toolchains-on-zig-c-cache-disk.md) does. Sindri then finds the `.extracted` marker and installs nothing.
  - It holds the `rust` and `zig` toolchains and the `cargo_crates` stores, recognised by their contents (`bin/rustc`, `zig` with `lib/std`, crate directories with `.cargo-checksum.json`).
  - The key (`rust-cache.mjs`) is `sindri-rust-v1-<platform>-<digest>` over the `rust` and `zig` toolchain blocks of `WORKSPACE.kdl`, every `cargo_crates` declaration and the lockfiles they name.
  - It is filled only by runs that may write disks (`fill-disks`: the backstop, dispatched runs on `main` or the release-please branch), after every check passed, through a second mount with `commit: if-missing`, and only when the job itself extracted the Rust and Zig toolchains and a crate store (a Cargo action ran; `rust_fmt` requests only `rust`). A job whose Cargo targets were all cache hits, or that failed, commits nothing for the key. A run cancelled during the fill can still commit a partial disk without `.complete`; later runs treat it as empty, and the key stays unfilled until a pin or lockfile change, as for the other disks ([0061](0061-sync-resolver-disk-filled-on-main.md)).
  - The mount step continues on error, and every tree is named by Sindri's digest of its declaration, so a missing, outdated or unmounted disk costs a download, never a failed or wrong build. Writes from flex runners are not yet verified (0086); nothing depends on them.
- **No dependencies-only action yet.** Dependency recompilation is about 40% of a changed Rust action with the fixture crates; it does not dominate, so the revisit step of 0083 decision 1 is not triggered. The larger share is `zig cc`'s fresh cache in every action, which is follow-up work (#484).

## Alternatives rejected

- **Putting the Rust trees on the Zig C-dependency disk** (`sindri-toolchains`, 0062): the `checks` disk mounts only when a check compiles Sindri, and its key does not cover the Rust pin or `Cargo.lock`.
- **`actions/cache` for `.sindri/toolchains`:** a tar restore of 1.2 GB rewrites the files that extraction writes, which is most of the cost saved.
- **Keeping every extracted toolchain and store on the disk:** the Bun package store changes with every `bun.lock` change, which the key would then have to cover, filling a new 1 GB disk for each.
- **Filling the disk from the read mount (`commit: if-missing` before the checks):** a failed or all-cache-hit job would commit an empty disk, and the key would never be filled.
- **A step that lists the Rust checks in `validate.ts` or the workflows:** the tags already select them, and a list would drift from them.
- **Tagging in `sindri sync`:** `ci` tags are this repository's convention, not Sindri's; the resolver creates targets for any workspace.

## Consequences

- **Offline-only failures.** Linux actions run without the network (`bwrap --unshare-net`); macOS actions can reach it, so a Rust build that needs the network (a crate not in the store, a Cargo command without `--offline` or the source replacement) passes the local gate and fails on Linux. #431 hit one: `cargo clippy` re-runs `cargo check` without `cargo_offline`'s flags. Such a failure now shows in the next backstop run, the release `verify`, or a dispatched run. A worker asks the owner for a dispatched Linux run before merging a change to the Rust rules (`libs/roc/build-rules/platform/Rust.roc`, `rust_*.roc`, `cargo_lockfile.roc`), the crate store (`cargo_store.zig`, `cargo_lock.zig`), the Rust toolchain pin, or a new crates.io dependency with a build script or proc macro (`CONTRIBUTING.md`, Validation; `docs/standing-rules.md`).
- The disk is about 1.2 GB per key on linux-x64, and a `Cargo.lock` or pin change starts a new key, which the backstop fills on its first run that executes a Rust action. Unused keys are evicted after 7 days.
- The restore path on Linux (a `bwrap --ro-bind` of a linked tree) is first exercised by the run after the first fill. If it fails, the job fails on the Rust actions; removing the read step restores the old behaviour.
- `//:test-rust-ci-tags` reads every `BUILD.kdl`, so it is `ci=always`.
- The dependencies-only action comes back when a real crate's dependency tree (the SpacetimeDB client SDK, 0083) makes dependency compilation most of a changed action: re-measure then with the method above.

## Links

- #435, #424; #430, #431, #433; follow-up #484
- [0022](0022-sindri-zig-c-cache-sticky-disk.md), [0062](0062-sindri-toolchains-on-zig-c-cache-disk.md), [0083](0083-rust-in-sindri.md), [0086](0086-local-checks-gate-merges.md)
- `.github/actions/rust-cache/`, `.github/workflows/reusable-ci.yaml`, `scripts/rust-ci-tags.ts`
