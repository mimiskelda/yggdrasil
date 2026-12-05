# 0088. `rust_test` finds its Cargo package from the manifest in its directory; `rust_binary` always exposes its executable

- Status: Accepted
- Date: 2026-11-30

## Context

[0083](0083-rust-in-sindri.md) (decisions 2 and 9) has the `sync` resolver write only `srcs` and `deps`, with every other attribute defaulting from the target: "the Cargo package is the target name". The resolver also names a crate's test and lint targets after their role, `rust_test "test"` and `rust_clippy "clippy"`. For those two the default would select a package called `test` or `clippy`.

#430 also has `rust_binary` add `ExecutableInfo` only when `output_path` is set. Without `output_path` the binary would stay inside the action, so the resolver's `rust_binary` targets would build something `sindri run` cannot hand to `smoke_test` or `release_asset`.

Building the fixtures showed a third gap: rustc strips macOS release binaries with its own `rust-objcopy`, which loads `libLLVM.dylib` from the toolchain's `lib/` only through the fallback library path that rustup sets. Run straight from the Sindri toolchain it aborted, and Cargo shipped the binary unstripped with a warning.

## Decision

- **`rust_test` (and `rust_clippy`)** select the crate whose `Cargo.toml` is in the target's directory, with `cargo test --manifest-path <dir>/Cargo.toml`. `package` still selects one by name (`-p <package>`). `Rust.package_selector` holds the rule, so `rust_clippy` (#431) uses the same one. `rust_binary` and `rust_static_library` keep 0083's default, because the resolver names those targets after the package.
- **`rust_binary`** always copies the executable, to `output_path` or by default `dist/<package dir>/<bin>`, and always provides `ExecutableInfo`.
- **The Cargo prelude** sets `DYLD_FALLBACK_LIBRARY_PATH` to the toolchain's `lib/` (then `/usr/local/lib:/usr/lib`, the default), as rustup does. Linux ignores it.

## Alternatives rejected

- **The resolver writes `package` on test and clippy targets:** it breaks 0083's rule that the resolver writes only `srcs` and `deps`, and a hand-written target would need it too.
- **Defaulting to the directory name:** a crate's package name need not match its directory.
- **`strip = false` in the release profile, or `-C strip=none`:** it changes the binaries instead of fixing the toolchain's environment.

## Consequences

- A `rust_test` target needs no attributes beyond `srcs`, `deps` and its `ci=affected` tag.
- A `rust_test` at the repository root would select the virtual root manifest, so every member's tests; root targets should set `package`.
- 0083's decisions 2 and 9 stand otherwise.

## Links

- #430, #431, #433; [0083](0083-rust-in-sindri.md).
- `libs/roc/build-rules/rust_test.roc`, `rust_binary.roc`, `platform/Rust.roc`.
