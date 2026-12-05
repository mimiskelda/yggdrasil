# 0144. Rust actions unpack prebuilt crates.io dependencies from a cached action per action kind

- Status: Accepted; one Cargo invocation for every triple superseded by 0214
- Date: 2026-12-03

## Context

Every Rust action starts from an empty `CARGO_TARGET_DIR` ([0083](0083-rust-in-sindri.md), decision 6). So `rust_test`, `rust_clippy` and `rust_binary` of one crate each compile the same crates.io dependencies, and any changed input compiles them again (#516).

Measured before this decision ([#516](https://github.com/mimiskelda/hoddmimir/issues/516#issuecomment-7384638135)):

- Dependencies are 91–96% of each action of the serde-based fixtures and 53–67% of `cross-fixture`'s.
- In CI, 14 Rust actions spend 68.6 s in Cargo, about 60 s of it on dependencies.

With four fixture crates that was too little to act on. Brokkr's reducers will be Rust crates sharing heavy crates.io dependencies, so the cost grows with every crate. The owner asked for the mechanism ahead of them.

The fix had to:

- keep actions hermetic and remotely cacheable (0083);
- make Cargo's fingerprints hit from another exec root;
- fit Draupnir's 95 MiB upload limit per blob.

Cargo decides freshness per unit. Building a target directory in one exec root, then running the crates' real commands in another (Cargo 1.100, darwin arm64), showed what breaks a hit:

- **RUSTFLAGS.** The prelude passed `--remap-path-prefix=<exec root>=.` in `CARGO_ENCODED_RUSTFLAGS`. Cargo fingerprints RUSTFLAGS, so every target-platform dependency was rebuilt ("the rustflags changed").
- **The linker and the C compiler.** The prelude set `CARGO_TARGET_<TRIPLE>_LINKER` to an absolute path in the exec root. Cargo fingerprints the linker, so every target unit was rebuilt ("the config settings changed"). It also set `CC_<triple>` to an absolute path, and the build scripts of `cc`-crate dependencies (`ring`, `zstd-sys`) track `CC_<triple>` with `rerun-if-env-changed`, so they reran and rebuilt their C ("the env variable CC_x86_64_unknown_linux_gnu changed").
- **Modification times.** Cargo rebuilds a unit whose dependency's output is newer than its own. Unpacked files that keep their original times, or are touched one after another, invalidate each other ("the dependency `serde` was rebuilt (… 1280000ns after last build …)").
- **Build-script output** names the old `OUT_DIR`. Cargo already relocates it: it records the directory in `root-output` and replaces it when it reads the output. A test binary linking `ring` and `zstd-sys` static libraries from a moved target directory linked and ran.
- **Registry sources need no attention.** Cargo does not check mtimes for registry packages, and the units' hashes do not depend on the exec root, `CARGO_HOME` or the store's path.

With all four handled, every crates.io unit was fresh from the second exec root, in test, clippy and cross-compiled release builds.

Two more facts shaped the design:

- **Feature unification.** Cargo resolves features per build invocation. One `cargo build --workspace` can give a dependency other features, and so other unit hashes, than a crate's own action resolves.
- **Scheduling.** Sindri schedules every action of a dep target whenever a dependent is built. A target's actions run one after another, and a dependent's action waits for all actions of its direct deps.

## Decision

- **A rule `rust_deps`, one target per action kind.** The root `BUILD.kdl` declares three:
  - `//:cargo-deps-test`, `mode "test"`: what `cargo test` builds.
  - `//:cargo-deps-clippy`, `mode "clippy"`: what `cargo clippy --all-targets` checks.
  - `//:cargo-deps-release`, `mode "build"`, `targets "host" "x86_64-unknown-linux-gnu" "aarch64-unknown-linux-gnu"`: what `cargo build --profile release` builds, for each listed triple the `rust` toolchain has a std for, in one Cargo invocation.

  Each target has one cached action. Its inputs are the root `Cargo.toml` and `Cargo.lock` (`//:cargo-workspace`), every member's `Cargo.toml` (`srcs`, a glob), the `zig cc` runtime and the toolchains. So the key is the lockfile, the manifests (which fix every feature set), the triples, the profile and the toolchains. Separate targets let the three actions run in parallel, and each crate action waits only for its own kind's.
- **Every feature set, in one directory.** The action gives each member stub sources:
  - an empty `src/lib.rs`;
  - a `build.rs`, so the member's build-dependencies build;
  - a `main` at every `.rs` path and `[[bin]]`/`[[test]]`/`[[bench]]`/`[[example]]` name its manifest declares.

  It then runs the mode's command once per member, with `--manifest-path`, as the crate's own action selects it. Each member's feature selection is built exactly. Units that several members share are built once, since Cargo finds them fresh. A member Cargo fails on is skipped with a warning, and its actions build what the archive lacks.
- **Only crates.io units leave the action.** Only units of packages that `Cargo.lock` takes from a registry are kept. A stub's unit must never reach a crate's action: Sindri hardlinks inputs from the CAS, whose mtimes are older than the unpacked files, so Cargo could find a stub fresh.
- **The archive is relocatable.** Before packing:
  - build-script `root-output` and `output` get the placeholder `/sindri-cargo-target` in place of the target directory;
  - rustc's `.d` files are dropped (Cargo keeps its own dep-info);
  - the object files macOS leaves for debuggers (`*.rcgu.o`) are dropped;
  - entries are sorted, with fixed times and owner;
  - the tar is compressed with xz preset 1 on 4 threads: about 0.7 s, against 5 s for the default preset, and 4–5 times smaller than the tar.

  The action prints the file count, the size and a warning past 90 MiB.
- **Crate actions unpack the archive of their kind.**
  - `rust_test`, `rust_clippy`, `rust_binary` and `rust_static_library` read the dep whose `RustDepsInfo` mode matches (`build:<profile>` for a binary's profile). After the prelude, they extract it into `CARGO_TARGET_DIR` and give every file the same modification time, now.
  - The archive reaches the action as an input through the dep's `DefaultInfo`.
  - An action with no matching dep builds its dependencies itself, for example a `dev`-profile binary.
  - `./sindri sync` adds the dep by rule: `rust_test` gets `-test`, `rust_clippy` gets `-clippy`, and `rust_binary` and `rust_static_library` get `-release`. `rust_library` gets none, since it passes its deps' files on to every dependent.
- **Nothing Cargo fingerprints names the exec root.** This applies to every Rust action:
  - `zig cc`, `zig ar` and `pkg-config` are named bare, and found through the wrappers directory on `PATH`.
  - The remaps move from `CARGO_ENCODED_RUSTFLAGS` into `sindri-rustc`, a `RUSTC_WRAPPER` that appends `--remap-path-prefix=<exec root>=.` and `--remap-path-prefix=<store>=/cargo_crates` when rustc runs. Debug info and panic messages keep the paths they had. The wrapper is a bash script. Debian's and Ubuntu's `/bin/sh` is dash, and dash drops environment variables whose names are not shell names, such as `CARGO_BIN_EXE_binary-fixture`, before it execs rustc. The first Linux CI run failed on that (`env!("CARGO_BIN_EXE_binary-fixture")` was not defined). Cargo's `trim-paths`, which would need no wrapper, is still unstable in 1.100.
- **A test proves the hit.** With `fresh_deps #true`, an action first runs its Cargo command (building, not running) with `--message-format=json`. It fails if any package outside the workspace was not fresh. Every fixture's test, clippy, binary and static-library target sets it. Each Linux CI run that executes them, from an archive another action built in another exec root (or on another machine, through the remote cache), is that test.

### Measurements

The table below is from darwin arm64, against `main`. Runs alternated before and after, three of each. The machine was loaded by other sessions: load average 19–38, so wall times are noisy. "Action time" is the summed `run_ms` of the executed Rust actions in `--trace`, including the deps actions after the change. The runs were `sindri test //libs/rust/...` then `sindri check //libs/rust/...`:

- **Full miss:** a comment appended to the root `Cargo.toml`, which is an input of every Rust action.
- **Source-only:** a comment appended to `binary-fixture/src/main.rs`.

| Run | Before: action time | After: action time | Before: wall (test + check) | After: wall |
| --- | --- | --- | --- | --- |
| Full miss | 175.6 / 173.7 / 141.7 s | 90.9 / 92.4 / 84.3 s | 37.9 / 35.7 / 29.7 s | 38.4 / 44.7 / 36.7 s |
| Source-only (binary-fixture) | 16.5 / 52.2 / 18.3 s | 5.6 / 6.9 / 6.3 s | 13.5 / 36.9 / 15.1 s | 5.9 / 7.3 / 6.7 s |

- **Full miss.** The deps actions took 12–19 s (test), 12.5–16.7 s (release, three triples) and 9.3–19 s (clippy). The crate actions then took 3.1–4.4 s each, against 8.4–20.1 s before. Action time halves. Wall time stays level: the deps action and one crate action now make the critical path, as long as the slowest crate action did before.
- **Source-only.** The crate's test, clippy and binary actions compile only the crate.
- **Every fixture action** with `fresh_deps #true` reported every crates.io dependency fresh.
- **Archives on darwin:** test 12.1 MB (171 files), clippy 8.7 MB (165), release 18.2 MB (307, three triples). Each is well below 95 MiB.

**Linux CI** (`checks` job, linux-x64, run 47188320119). This is the cleaner measurement. Every Rust action executed, since the prelude changed, so it is a full miss. Times are Cargo's own `Finished … in` times, summed per action:

| | Before (run 46795306964) | After |
| --- | --- | --- |
| Deps actions (test / clippy / release, two triples) | none | 14.3 / 13.1 / 13.2 s |
| 14 crate actions, Cargo time | 68.6 s (1.3–8.3 s each) | 7.9 s (0.3–1.1 s each, the `fresh_deps` pass included) |
| Total Cargo time | 68.6 s | 48.4 s (−29%) |
| Slowest Cargo chain | 8.3 s | 14.3 + 1.1 s |

- **Full miss:** about 20 s less Cargo time, but the critical path grows by about 7 s, because a deps action builds every member's dependencies before any crate action starts.
- **Source-only change:** each affected crate action costs its 0.3–1.1 s instead of 1.3–8.3 s. That is the case the share of the work is meant for: Brokkr's crates on shared dependencies.
- **Archives on Linux:** test 20.2 MB, clippy 16.6 MB, release 13.8 MB (two triples).
- All 18 `fresh_deps` checks (test, clippy, binary and static-library actions of every fixture) were fresh. The Sindri performance gate passed.

## Alternatives rejected

- **A dependency action per crate.** It keeps feature sets exact, but nothing is shared between crates, which is the point for Brokkr's many crates on the same dependencies.
- **One `cargo build --workspace` per mode.** Features unify across all members, so a crate's own build can resolve a dependency with fewer features, which is another unit hash and a miss.
- **One target with an action per mode and triple,** like `zig_cc_runtime`. Sindri runs a target's actions one after another and runs all of them for any dependent. A test action would wait for the release builds of every triple.
- **An archive per triple for the release mode.** Host actions do not know the host's triple at analysis, so they would take every triple's archive as inputs anyway. One Cargo invocation builds the host units (build scripts, proc macros) once for all triples.
- **`profile.*.trim-paths` instead of the wrapper.** It is unstable in Cargo 1.100 ("config profile `dev` is not valid"), and it would change the paths in debug info and panic messages from what 0083 chose.
- **Remapping with RUSTFLAGS and a fixed exec-root path.** There is no fixed exec root on macOS, and none under remote execution.
- **sccache or another compiler cache.** It is a daemon and host state outside the action's inputs, so it is neither hermetic nor remotely cacheable through Sindri, and it needs a backend.

## Consequences

- **A source-only change no longer compiles dependencies.** It changes a crate's `srcs`, not a manifest or the lockfile. Its actions unpack the archives the remote cache already holds.
- **A full miss runs four actions before the crate actions.** A full miss is a lockfile, manifest, Rust rule or toolchain change. On it, the deps actions (three on Linux CI; `zig_cc_runtime` as before) run first, and the crate actions then wait for their kind's archive. The critical path is the deps action plus one crate action. Before, it was the slowest crate action. The total work falls, since each crates.io unit is built once per kind, not once per action.
- **Every full miss builds every member's dependencies for every kind,** even when one crate's tests were asked for. The release archive builds them for each listed triple, whether or not any crate cross-compiles all of them. Trim `targets` when a triple is not used.
- **Uploads.** Three archives of 9–20 MB each (see Measurements) go to the remote cache once per lockfile and toolchain. Before, the crate actions uploaded only their own outputs.
  - Debug info dominates as dependencies grow, and the test and clippy archives (dev profile) are the largest.
  - When an archive nears 95 MiB the action warns. Past it, Sindri skips the upload and every CI job builds the archive itself.
  - The levers, in order: `[profile.dev.package."*"] debug = "line-tables-only"` in the root `Cargo.toml` (a repository choice: smaller and faster, with no variable-level debug info for dependencies); release targets per triple; a higher xz preset, which costs seconds per build.
- **Archive bytes are reproducible only in part.** On macOS, build-script executables and proc-macro dylibs differ between exec roots. A crate action's key includes the archive's digest, so two machines share crate action keys only when they share the deps action's output through the remote cache, as for 0096's runtime archive.
- **Freshness can regress silently.** A new absolute path in an environment variable a build script tracks, or in the prelude's Cargo configuration, makes Cargo rebuild dependencies in every action, as the cases above show. The fixtures' `fresh_deps` catches it when their actions run.
- A crate whose manifest the stubs cannot satisfy loses its share of the archive: the deps action warns, its actions build their own dependencies, and `fresh_deps` on it would fail.
- Rust actions need `/bin/bash` on the host or worker, for the rustc wrapper.
- Rust action keys change once, since the prelude changed, so every Rust action and the `zig cc` runtime run once.

## Links

- #516; #515 (the earlier measurement); #345.
- [0083](0083-rust-in-sindri.md), [0096](0096-prebuilt-zig-cc-runtime.md), [0098](0098-cached-zig-test-actions.md), [0102](0102-fixed-toolchain-mount-path.md), [0126](0126-typed-command-construction.md).
- `libs/roc/build-rules/rust_deps.roc`, `libs/roc/build-rules/platform/Rust.roc`, `libs/zig/sync-rust/src/resolve.zig`, the root `BUILD.kdl`.
