# 0200. Build-rules toolchain modules: Clippy's offline Cargo config, the deps archive's name filter, Zig's fetch and absolute `PATH`, Bun's `--if-present` and workspace guard, Buf's cache variable

- Status: Accepted
- Date: 2026-12-04

## Context

The shared toolchain modules of `libs/roc/build-rules` (`platform/Rust.roc`, `Bun.roc`, `Zig.roc`, `Buf.roc`) are described in its README and in decisions [0083](0083-rust-in-sindri.md), [0088](0088-rust-test-package-from-manifest.md), [0093](0093-rust-musl-deferred.md), [0096](0096-prebuilt-zig-cc-runtime.md), [0098](0098-cached-zig-test-actions.md), [0102](0102-fixed-toolchain-mount-path.md), [0126](0126-typed-command-construction.md), [0144](0144-prebuilt-cargo-dependencies.md) and [0196](0196-rust-workspace-members-per-action.md). A few reasons were recorded only in code comments, which [0160](0160-no-code-comments.md) removes. This record keeps them; it states only what those comments said.

## Decision

- **Rust: Clippy's offline settings live in the action's Cargo config too.** `cargo clippy` runs `cargo check` again through `cargo-clippy`, without the command-line `--offline` and `--config` of `cargo_offline`, so a clippy action's fresh `CARGO_HOME` config (`clippy_config`) sets them as well ([0094](0094-rust-checks-and-toolchain-disk.md) records the failure this prevents).
- **Rust: the `rust_deps` archive drops a registry package that shares its name with a path package.** It keeps only the units of packages `Cargo.lock` takes from a registry and no workspace (path) package shares the name of: a stub's unit must never reach a crate's action.
- **Zig: `zig build --fetch` runs before the build.** A seeded cache already holds the build runner, so `zig build` would not unpack the package's `.url` dependencies into its `zig-pkg/` itself.
- **Zig: the action makes its `PATH` entries absolute** (`AbsolutePath`). A remote worker gives toolchain paths relative to the exec root, which a command's working directory (the package directory) would break.
- **Bun: workspace dependencies build with `bun run --filter '<name>^...' --if-present build`.** `^...` selects the package's dependencies without the package; `--if-present` lets a package with no workspace dependencies, for which `^...` matches nothing, build nothing instead of failing.
- **Bun: a cached action stops unless `//:bun-workspace` is among its inputs.** Without the root workspace files Bun would fail to install, or lint and format with its default settings.
- **Buf: run targets forward `XDG_CACHE_HOME`.** Buf keeps its cache there (else under `HOME/.cache`).

## Alternatives rejected

- Rationale not recorded.

## Consequences

- None beyond what the code already does; this record only keeps the reasons.

## Links

- #906, #882.
- `libs/roc/build-rules/platform/Rust.roc`, `Bun.roc`, `Zig.roc`, `Buf.roc`.
