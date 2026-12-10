# Rust crates

Adding a crate, the targets and releases: `CONTRIBUTING.md`, "Rust crates". Design: `docs/decisions/0083-rust-in-sindri.md`.

- Every `[package]` sets `publish = false` itself and a literal `version`; `./sindri run //:release-config` fails otherwise (release-please's `cargo-workspace` plugin rewrites the literal, and nothing is published to crates.io).
- A test fixture crate is named `<name>-fixture`, keeps version `0.0.0` and has no `release-please.json`: fixtures are never released, and the generator fails on a fixture's marker.
- Inherit `edition`, `rust-version`, shared crates.io versions and `[lints]` from the root `Cargo.toml`; do not add a crate-level `rustfmt.toml`, `clippy.toml` or `.cargo/config.toml`.
- Dependencies come from crates.io only: Sindri's offline crate store (defined by the `cargo_workspace` target `//:cargo-workspace` from `Cargo.lock`) cannot fetch git dependencies or other registries. Commit `Cargo.lock` with the manifest change.
- `./sindri sync` owns the `srcs` and `deps` of the crate, `test` and `clippy` targets; `rust_fmt` and `rust_fmt_check` targets are hand-written. Tests and checks need no tag: `sindri test` and `sindri check` select them by their rules' providers.
- A crate outside `libs/rust` (under `apps/**`) needs its own entry in the root `members`: its path, or a glob that matches only crate directories. Each Rust action keeps only the entries that match a crate it sees (decision 0196), so entries in several places are fine; `Cargo.toml`'s `members` must stay one `[workspace]` array of strings for that rewrite.
- Sindri actions see only the crates they build: a file a crate reads at compile time (`include_str!`) must be in its `srcs`, marked `(keep)`.
- A crate linked into Zig uses `panic = "unwind"`, wraps every exported function in `catch_unwind`, has no LTO, and joins the binary's one umbrella static library (decision 0083, item 8).
- Rust build, test and clippy targets depend on `//:zig-cc-runtime` (the prebuilt `zig cc` runtime, decision 0096); `./sindri sync` adds it, and a target without it fails analysis. A change to the `zig cc` wrapper or to the link flags Cargo passes can make Zig miss that runtime and build it again in every action, silently: check that `zig_cc_runtime`'s links still cover them (0096 has the measurement).
- Rust test, clippy, binary and static-library targets also depend on a prebuilt crates.io dependency archive (`//:cargo-deps-test`, `-clippy`, `-release`; decision 0144), which `./sindri sync` adds. Nothing Cargo fingerprints may name the exec root (RUSTFLAGS, the linker, `CC_*`/`AR_*`/`PKG_CONFIG`): an absolute path there makes every action rebuild every dependency, silently. The fixtures' `fresh_deps #true` fails their actions when that happens; keep it on them.
