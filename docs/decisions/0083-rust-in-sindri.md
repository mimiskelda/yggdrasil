# 0083. Rust in Sindri: Cargo per target, one multi-archive toolchain, a vendored crate store, `zig cc` as the linker

- Status: Accepted
- Date: 2026-11-30

## Context

The owner decided that Rust comes into the monorepo (#424), built and tested offline through Sindri like Zig, Roc and TypeScript. The likely first consumer is a small crate wrapping the SpacetimeDB client SDK, built as a C-ABI static library and linked into the Zig `brokkr` binary. That still depends on a spike, so the design must not rely on it alone. #425 asked for the toolchain, offline crates, workspace shape, cross-compilation, rules and `sync` to be settled before the rules are written.

The facts below come from experiments with rustc and cargo 1.100.0 and Zig 0.17.1 on an aarch64 Mac. The extracted dist archives were made read-only and run under `env -i`, with a fresh `CARGO_HOME`. Linux binaries were run in Docker.

- **Toolchain archives.** A Rust release is one archive per component in the channel manifest (`channel-rust-<version>.toml`, with `xz_url` and `xz_hash`).
  - Sizes for aarch64-apple-darwin: rustc 51 MB, cargo 9 MB, rust-std 31 MB per target, rustfmt 1.5 MB, clippy 3 MB.
  - The combined `rust-<version>-<host>` archive is 157 MB. It is mostly docs and llvm-tools, and it has std for the host only.
  - Each component sits in its own top directory. No two components share a file path except `manifest.in`, and no archive contains a symlink.
  - rustc is relocatable and runs from a read-only tree.
- **Sysroot.** rustc finds std only in its sysroot.
  - `RUSTFLAGS=--sysroot` reaches neither build scripts nor proc macros under `--target`; both fail with E0463.
  - rustfmt, clippy-driver and cargo-clippy load `librustc_driver` through `@loader_path/../lib`.
  - So every component must be extracted into one merged tree. With that tree, `cargo fmt --check` and `cargo clippy` work.
- **Offline crates.** A Cargo directory source can be built from the `.crate` files alone: verify each against the `checksum` in `Cargo.lock`, extract it, and write a `.cargo-checksum.json` of `{"files":{},"package":"<sha256>"}`. Then `cargo build --offline` works with an empty or read-only `CARGO_HOME`, a read-only vendor directory and a read-only `Cargo.lock`.
  - A `local-registry` source also needs per-crate index entries (deps, features), which cannot be derived from `Cargo.lock`, and it needs a writable `CARGO_HOME`.
  - A pre-filled `CARGO_HOME` needs Cargo's internal binary index cache.
- **Partial workspaces.** In a workspace whose `members` glob matches only some crates, `cargo build --locked` (or `--frozen`) fails with `cannot update the lock file`, because Cargo wants to prune the missing members from the lockfile. `--offline` without `--locked` prunes and builds.
- **Linking into Zig.** A `staticlib` builds for any target with no linker configured. `zig build-exe main.zig lib<name>.a -lc` links it natively.
  - For the four Linux targets (x86_64 and aarch64, gnu and musl), linking also needs `-lunwind`, or it fails on `_Unwind_Resume`. Zig then builds LLVM libunwind. That flag is needed even with `panic = "abort"`, because the prebuilt std refers to `_Unwind_GetIP`.
  - No compiler-rt or probestack symbol clashed. `-target x86_64-linux-gnu.2.17` set the glibc floor. All four binaries ran, and `catch_unwind` returned an error code to Zig.
  - Two staticlibs from the same rustc linked into one binary. Two built with `lto = true`, or by different rustc versions, failed with `duplicate symbol: rust_eh_personality`.
  - Zig 0.17 has removed `@cImport`, and `zig translate-c` on a cbindgen header ran for over 18 minutes without finishing. Hand-written Zig `extern fn` declarations worked.
- **Linking with `zig cc`.** As Cargo's linker, `zig cc -target <zig triple>` linked pure Rust binaries for all four Linux targets, and on macOS it also linked host build scripts and the `serde_derive` proc macro.
  - It needs a wrapper that drops `-Wl,--fix-cortex-a53-843419` (aarch64).
  - musl also needs `-C link-self-contained=no`, or the link fails with `duplicate symbol: _start`.
- **Target directories.** Cargo's freshness depends on mtimes and on the absolute paths of the vendor directory and the sysroot. Moving either one rebuilds every dependency.

## Decision

1. **Cargo drives each build (owner).** A Rust target's action runs one Cargo command, for example `cargo build -p <package> --offline --release --target <triple>`. Sindri does not call rustc per crate.
   - Cargo already handles features, build scripts and proc macros. Reimplementing them over rustc is the larger job, and the owner chose the simpler path.
   - **Cost.** The action is the unit of caching. A change to a crate rebuilds all of its crates.io dependencies inside that action, and nothing below the target level is shared between targets or through Draupnir.
   - **When to revisit.** If Rust actions in CI or locally spend most of their time recompiling unchanged dependencies, add a dependencies-only action per target whose `target/` is passed on as a tar archive. Calling rustc directly comes back only if that is not enough, or if remote execution needs units finer than a target.
2. **`./sindri sync` derives Rust deps from `Cargo.toml` (owner).** A Wasm resolver, `libs/zig/sync-rust`, declared like `sync-typescript` (resolver protocol v1), reads `**/Cargo.toml` and `**/BUILD.kdl`.
   - **Provides.** Each workspace crate provides `cargo:<package name>`. The prefix keeps crate names apart from npm names.
   - **Deps.** A path or `workspace = true` dependency on another workspace crate becomes `{"import": "cargo:<name>"}`: `[dependencies]` and `[build-dependencies]` on the crate's targets, `[dev-dependencies]` on its test and clippy targets. Registry dependencies give no dep, because they come from the crate store.
   - **Every Rust target** also gets `{"dir": "", "name": "cargo-workspace"}`.
   - **Targets.** The resolver returns the crate target, named after the package and set by the crate's shape: `rust_static_library` when `[lib] crate-type` has `staticlib`, otherwise `rust_library` for a library and `rust_binary` for each binary. It also returns `rust_test "test"` and `rust_clippy "clippy"`. Their `files` are `Cargo.toml`, `build.rs` and `src/**/*.rs` (plus `tests/`, `benches/` and `examples/` for the test target).
   - **`use` paths are not read.** Cargo already refuses an extern crate that `Cargo.toml` does not declare, and Cargo 1.100 warns about declared crates that are never used (`cargo::unused_dependencies`). `use` paths would add nothing, and they do not name packages reliably (`package =` renames, `crate::`, macros).
3. **The toolchain is one `rust` node made of several archives.**
   - A `platform` of Sindri's `toolchain` node can list several `archive url sha256` children instead of one `url`/`sha256`.
   - All of a platform's archives are extracted, with `strip_components`, into one read-only tree. That tree is the merged sysroot.
   - A path that two archives both write is an error unless an `exclude` glob on the archive drops it. The Rust archives use `exclude "manifest.in"`.
   - The digest covers every archive's sha256 and excludes, in order.
   - **Contents, per host:** rustc, cargo, rust-std for the host, rustfmt and clippy (about 95 MB compressed), plus rust-std for whichever of `x86_64-unknown-linux-gnu` and `aarch64-unknown-linux-gnu` is not the host (31 MB each). Each platform lists its own archives: a cross target's rust-std on a Linux host of the same triple would collide with the host's. `strip_components=2` and `path "bin"`.
   - With no symlinks in any archive, the toolchain also works for remote execution.
   - **`mise.toml`** pins `rust = { version = "1.100.0", components = "rustfmt,clippy", targets = "..." }`, which mise installs through rustup. `scripts/toolchain-pins.ts` compares versions, as it does for Zig.
4. **Crates come from a vendored-sources store.**
   - `WORKSPACE.kdl` declares `cargo_crates "cargo_crates" lockfile="Cargo.lock"`.
   - Sindri parses the lockfile and fetches every registry crate in it (all of them, for every platform: `cargo vendor` does the same, and a filtered store was not tried) from `https://static.crates.io/crates/<name>/<name>-<version>.crate`. It checks the sha256 against the lockfile `checksum` before storing the crate in `LocalCas` and again before extracting it, with an index under `.sindri/cache/cargo-crates/` as for Bun.
   - It extracts each crate's regular files into `<name>-<version>/` with the `.cargo-checksum.json` above, read-only, keyed by a layout version, the name and the lockfile sha256.
   - Actions request it like a toolchain and point Cargo at it with `--config 'source.crates-io.replace-with="sindri"' --config 'source.sindri.directory="<mount>"'`. The repository commits no source replacement, so a plain `cargo` in a shell still works online.
   - **Unsupported sources** are build errors that name the crate: git dependencies (no lockfile checksum), other registries (`registry+`/`sparse+` other than crates.io), and a crate without a checksum.
5. **One root Cargo workspace and one `Cargo.lock`.**
   - The root `Cargo.toml` (`members` by glob, for example `libs/rust/*`, with `[workspace.lints]`), `Cargo.lock`, `rustfmt.toml` and `clippy.toml` form the target `//:cargo-workspace`.
   - An action's inputs are the target's own sources, the sources of its workspace crate deps, and that target. It does not get the whole workspace.
   - Because Cargo would prune a partial workspace's lockfile, actions copy `Cargo.lock` writable and build with `--offline` but not `--locked`. The store holds only the locked versions, so Cargo cannot resolve anything else.
   - A root check target runs `cargo metadata --offline --locked` over every workspace crate and fails when `Cargo.lock` does not match the manifests.
6. **Cargo's state stays inside the action.**
   - `CARGO_TARGET_DIR` and `CARGO_HOME` are fresh directories in the exec root, and `CARGO_INCREMENTAL=0`. Toolchain and store paths are fixed per action.
   - Only the declared outputs (the binary, the archive, a log) leave the action. Sindri's action cache and Draupnir cache those outputs, and nothing incremental.
   - `--remap-path-prefix` for the exec root and the mounts keeps outputs free of sandbox paths.
   - The developer loop is plain `cargo` with the mise toolchain and the git-ignored `target/`.
7. **`zig cc` links everything, and Linux targets are gnu.**
   - Rust actions also request the `zig` toolchain. The rule writes a wrapper that runs `zig cc -target <zig triple>` and drops `-Wl,--fix-cortex-a53-843419`. That wrapper is `CARGO_TARGET_<TRIPLE>_LINKER` for the host (build scripts and proc macros) and for the target, and `zig cc`/`zig ar` are `CC_<triple>`/`AR_<triple>` for `cc`-crate build scripts.
   - **Linux** targets are `x86_64-unknown-linux-gnu` and `aarch64-unknown-linux-gnu` with a glibc floor of 2.31 (zig triple `x86_64-linux-gnu.2.31`), the same as Sindri's release binary. A staticlib must match the libc of the Zig binary that links it, so both rules default to that.
   - musl is a `target` choice for `rust_binary` only, with `-C link-self-contained=no`.
   - **macOS** builds natively. A crate that links Apple frameworks needs the host SDK, which was not tried. Cross-compiling to macOS is not supported.
8. **A static library linked into Zig.**
   - `rust_static_library` builds `--lib` for its `target` (set with `select`, like `zig_compile`'s `-Dtarget`). It provides the archive path and the libraries the Zig link adds: `c` and `unwind` on Linux, `c` on macOS. It does not pass rustc's `native-static-libs` list (`-lgcc_s`).
   - Crates for Zig use `panic = "unwind"` and wrap every exported function in `catch_unwind`, so a panic becomes an error code instead of killing the Zig process.
   - Their release profile does not use LTO.
   - All Rust code uses the single pinned rustc, and a Zig binary should link one umbrella Rust staticlib.
   - Zig declares the functions with hand-written `extern fn`. No C header is generated.
9. **Rules** live in `libs/roc/build-rules` with a shared `platform/Rust.roc` (toolchains `rust`, `cargo_crates`, `zig`; the wrapper; the Cargo flags). The cached ones are hermetic actions with a run step that copies outputs into the workspace, like `Bun.cached_target`.

   | Rule | What it does |
   | --- | --- |
   | `rust_library` | A source group with no action, like `zig_library`. Its files feed dependents' actions. |
   | `rust_binary` | `cargo build -p <package> --bin <bin>` for `target`. Optional `output_path`, which adds `ExecutableInfo` so `smoke_test` and `release_asset` work. |
   | `rust_static_library` | As in 8. `zig_compile` and `zig_test` turn its provider into a `-D` option that names the copied archive, and `build.zig` links it with `linkSystemLibrary("unwind")` on Linux. |
   | `rust_test` | `cargo test -p <package>` on the host only. A cached action. |
   | `rust_clippy` | `cargo clippy -p <package> --all-targets -- -D warnings`. A cached action. |
   | `rust_fmt` | `rustfmt` over its `srcs` with the root `rustfmt.toml`. `check #true` makes it a cached check; without it, a run target that rewrites the files, as for `zig_fmt`. |

   Attributes default from the target: the Cargo package is the target name, the profile is `release` for binaries and static libraries, and the target is the host's. The resolver therefore only has to write `srcs` and `deps`.

## Alternatives rejected

- **rustc per crate (owner):** fine-grained caching, but Sindri would have to reimplement Cargo's resolution, features, build scripts and proc-macro handling.
- **A resolver that reads `use` paths,** alone or together with `Cargo.toml` (see 2).
- **Hand-written Rust deps (owner):** they would drift as TypeScript deps did before #275.
- **One toolchain node per component** (`rustc`, `rust_std_<target>`, …): build scripts, proc macros, rustfmt and clippy all need one merged sysroot. Merging per action would mean copying hundreds of MB, or symlinks, which remote execution cannot carry.
- **The combined `rust-<version>-<host>` archive:** 157 MB, mostly docs (908 MB extracted) and llvm-tools, and it still lacks the cross targets' std.
- **A repackaged archive that we host:** it needs hosting and a repack step, and the checksums would no longer be upstream's.
- **rustup inside an action:** it needs the network.
- **A `local-registry` source:** its index cannot be derived from `Cargo.lock`, and the sparse index files that hold it change over time (yanks), so they cannot be pinned.
- **A pre-filled `CARGO_HOME`:** it depends on Cargo's internal binary index cache, and it must be writable.
- **A loopback registry in each action:** rejected for Bun in [0021](0021-bun-offline-package-store.md) for the same cost.
- **Supporting git dependencies now:** they have no lockfile checksum, so Sindri would have to pin its own tarball hash. GitHub archive bytes have changed before. Revisit with a pinned-source declaration when a needed crate exists only in git.
- **One workspace and lockfile per crate:** versions drift between crates, and each lockfile needs its own store.
- **The whole workspace as every action's input:** any Rust change would re-run every Rust action.
- **`--frozen` on a partial workspace:** it fails (see Context).
- **A persistent `target/` shared between actions, or Rust builds as run targets like `zig_compile`:** they would be warm, but not hermetic and not remotely cacheable. Cargo would also rebuild anyway whenever mount paths or mtimes differ.
- **musl by default:** the Zig binaries that link Rust are gnu, and a static library must match them.
- **A separate C cross toolchain** (a gcc or clang sysroot per target): Zig is already pinned and links every target.
- **`panic = "abort"` for static libraries:** it does not remove the libunwind need, and a panic would kill the host process.
- **cbindgen headers:** Zig 0.17 has no `@cImport`, and `translate-c` did not finish on the header.
- **LTO for static libraries:** two LTO staticlibs in one binary collide.

## Consequences

- Sindri gains multi-archive toolchains, with tests (#426).
- **Store.** It gains the `cargo_crates` store and its parser (#427). The store is platform-independent and includes crates for every platform in the lockfile, Windows ones too.
- **Size.** About 150 MB of compressed Rust toolchain per execution platform, and about 600 MB extracted.
- **`--affected`.** `Cargo.lock` is in `//:cargo-workspace`, so a lockfile change marks every Rust target affected. A per-crate lockfile diff like [0031](0031-sindri-affected-bun-lockfile.md) is follow-up work if that hurts.
- **Warm runs.** A warm run skips unchanged Rust targets through the action cache and Draupnir, but a changed target recompiles its crates.io dependencies (decision 1). #435 measures that cost.
- **Libraries.** Crates used from Zig follow the panic, LTO and single-rustc rules in 8. A second Rust library for the same Zig binary goes into its umbrella crate rather than into a second archive.
- **Unsupported for now:** git dependencies, other registries, cross-compiling to macOS, and running tests for non-host targets.
- **Revisit triggers.** Rust builds go back to rustc per crate, or to a dependencies-only action, under the condition in 1. The workspace shape and store follow if Cargo ever lets `--locked` work on a partial workspace.

## Links

- #424 (epic), #425; the stories #426, #427, #429, #430, #431, #432, #433, #434 and #435.
- [0021](0021-bun-offline-package-store.md) (Bun package store), [0034](0034-sindri-sync-resolvers.md) (sync resolvers), [0037](0037-sindri-remote-cache-client.md) (remote cache).
- [`apps/sindri/README.md`](../../apps/sindri/README.md) (Toolchains, Bun packages, Sync), `libs/roc/build-rules`, `libs/zig/sync-typescript`.
