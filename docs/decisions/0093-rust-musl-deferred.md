# 0093. Rust targets are gnu and darwin only; musl waits for a consumer, and Rust actions have no pkg-config

- Status: Accepted
- Date: 2026-11-30

## Context

[0083](0083-rust-in-sindri.md) (decision 7) makes musl a `target` choice for `rust_binary`, with `-C link-self-contained=no`. Decision 3 of the same record lists the `rust` toolchain's contents, and they have no musl rust-std. Building for musl needs those archives in the pin: `x86_64-unknown-linux-musl` is 41 MB compressed and `aarch64-unknown-linux-musl` 31 MB. That is about 72 MB more on each of the four platforms, on top of about 150 MB. Every Rust action requests the toolchain, so every machine and CI runner would download them on its first Rust build, whether or not anything builds for musl. Nothing in the repository needs a static Linux binary yet.

0083 also leaves open how a crate that needs a system library fails. On macOS actions have no sandbox, so a build script could find a library through the host's `pkg-config`; across targets the `pkg-config` crate refuses with a message about cross-compilation.

## Decision

- **Targets (owner).** `Rust.cargo_targets` is `x86_64-unknown-linux-gnu`, `aarch64-unknown-linux-gnu`, `x86_64-apple-darwin` and `aarch64-apple-darwin`. This supersedes the musl part of 0083's decision 7: musl comes back when a consumer needs a static Linux binary, as a pin change (both musl rust-std archives on every platform, and in `mise.toml`) plus `-C link-self-contained=no` for those targets, for `rust_binary` only (#473).
- **No pkg-config.** The Cargo prelude points `PKG_CONFIG` and `pkg-config` on `PATH` at a stub that fails with a message naming the library and pointing at the crate's feature that builds the C library from source (`vendored`, `bundled`). It sets `PKG_CONFIG_ALLOW_CROSS=1`, so host and cross builds give the same message.
- **`-Wl,-O1`.** The `zig cc` wrapper drops it, as it drops `-Wl,--fix-cortex-a53-843419`: rustc passes it on Linux and `zig cc` ignores it with a warning on every link.

## Alternatives rejected

- **musl now:** about 72 MB more per platform for every Rust user, for no consumer.
- **A separate `rust_musl` toolchain** holding only the musl rust-std: build scripts and proc macros need one merged sysroot (0083, decision 3), and a second sysroot through `--sysroot` was not tried.
- **Accepting musl targets without the archives:** the build would fail on a missing `core`, far from the cause.
- **Leaving the host's `pkg-config` reachable:** a build would depend on what the machine has installed, and pass on macOS but not on Linux.

## Consequences

- A Rust binary for Linux is dynamically linked against glibc 2.31 or newer.
- A crate whose build script needs a system library fails until it is switched to a from-source feature.
- 0083 stands otherwise.

## Links

- #432, #473, #424; [0083](0083-rust-in-sindri.md).
- `libs/roc/build-rules/platform/Rust.roc`, `libs/rust/cross-fixture`.
