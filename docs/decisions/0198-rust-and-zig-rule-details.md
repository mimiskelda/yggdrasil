# 0198. Rust and Zig build rules: details of the `zig_compile` install prefix, the `rust_static_library` archive and the `cargo_lockfile` inputs

- Status: Accepted
- Date: 2026-12-04

## Context

The `rust_*`, `cargo_*` and `zig_*` build rules in `libs/roc/build-rules` are described in its README and in decisions [0083](0083-rust-in-sindri.md), [0096](0096-prebuilt-zig-cc-runtime.md), [0098](0098-cached-zig-test-actions.md), [0144](0144-prebuilt-cargo-dependencies.md) and [0196](0196-rust-workspace-members-per-action.md). A few smaller choices in their implementation were recorded only in code comments, which [0160](0160-no-code-comments.md) removes. This record keeps them; it states only what those comments said.

## Decision

- **`zig_compile` installs into a temporary `--prefix`, never the package's `zig-out/`**, so it does not replace a development build there, such as the one the `./sindri` launcher copies.
- **`rust_static_library` takes the one archive in the profile directory as the package's.** `--lib` builds only the package's library, and its dependencies are rlibs in `deps/`, so the only `.a` file in `$CARGO_TARGET_DIR/<target>/release` is the package's. No archive there means the package's `[lib] crate-type` lacks `staticlib`.
- **`cargo_lockfile` takes every member crate's sources as inputs, not only its `Cargo.toml`**, because Cargo needs a target to load a manifest.

## Alternatives rejected

- Installing `zig_compile` into the package's `zig-out/`: it would replace a development build there.

## Consequences

- A `rust_static_library` relies on Cargo keeping its dependencies as rlibs in `deps/`, out of the profile directory.
- A member crate missing from `cargo_lockfile`'s inputs fails the check, because Cargo would have to remove it from the lockfile.

## Links

- `libs/roc/build-rules/zig_compile.roc`, `rust_static_library.roc`, `cargo_lockfile.roc`
- #910
