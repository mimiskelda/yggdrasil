# plugin-rust

The `rust` plugin: the plugin for [`sindri sync`](../../../apps/sindri/README.md#sync). It is a Wasm module (sync protocol 2) that writes the root `cargo_workspace` target, derives the `srcs` and `deps` of the Rust targets of every crate in the root Cargo workspace, and the `srcs` of the root `cargo_lockfile` check, from the crates' `Cargo.toml` files, and fills the crate store of crates.io crates that the `cargo_workspace` target defines from `Cargo.lock`. It exports `sindri_plugin` (capabilities `sync` 2 and `store` 3), `sindri_resolve` and `sindri_store` ([decision](../../../docs/decisions/2026-12-07-sindri-plugins-sync-and-store.md), [sync protocol 2](../../../docs/decisions/2026-12-10-sync-plugins-declare-their-rules.md)). It is pure: Sindri reads the files and passes them in, and the plugin has no disk, network, clock or environment. Design: [decision 0083](../../../docs/decisions/0083-rust-in-sindri.md) (decision 2); the rules are in [`libs/zig/build-rules`](../build-rules/README.md#rust).

```kdl
// WORKSPACE.kdl
plugin "rust" wasm="//libs/zig/plugin-rust:wasm" {
    sync {
        include "**"
        exclude "apps/sindri/testdata/**"
    }
}
```

`include` must cover the root package (`**` does), because the resolver reads the root `Cargo.toml`, `Cargo.lock` and `rustfmt.toml` and returns the root `cargo_workspace` and `cargo_lockfile` targets. The `plugin "rust"` node needs no `store` child.

## The crate store

```kdl
// BUILD.kdl (root), written by sync
cargo_workspace "cargo-workspace" {
    srcs "Cargo.toml" "Cargo.lock" "rustfmt.toml"
}
```

The `cargo_workspace` target defines the store from the one `Cargo.lock` among its srcs ([decision](../../../docs/decisions/2026-12-10-target-defined-plugin-stores.md)); `WORKSPACE.kdl` declares only the `plugin "rust"` node. The store is named by the target's label, `//:cargo-workspace`, which the plugin treats as opaque. Rust rules request it through their dep on `//:cargo-workspace`, under the role `cargo_crates`, and find it at `$SINDRI_TOOLCHAIN_CARGO_CRATES`: a Cargo directory source of every crates.io crate `Cargo.lock` pins. The store answers in one round without fetching anything itself, and its contents do not depend on the platform (Sindri still keys it on the execution platform and the lock file, as every plugin store):

- Only crates whose `source` is crates.io (`registry+https://github.com/rust-lang/crates.io-index` or `sparse+https://index.crates.io/`) count. Workspace and path packages, which have no `source`, are skipped. A git source or another registry is an error, as is a crates.io crate without a `checksum` or one listed twice.
- The store takes one lock file: one given more fails naming them. `Cargo.lock` must be version 3 or 4.
- Each crate is an archive: `https://static.crates.io/crates/<name>/<name>-<version>.crate`, pinned by its `Cargo.lock` checksum, a `tar_gz` unpacked with one leading component stripped and normalized (regular files only) into `<name>-<version>`. A file `<name>-<version>/.cargo-checksum.json` holds `{"files":{},"package":"<checksum>"}`.
- The store is read-only.

This repository builds the plugin from `wasm="//libs/zig/plugin-rust:wasm"` before the build computes its keys; the nested build that makes it cannot itself use the store ([Store capability](../../../apps/sindri/README.md#store-capability)). It replaces the engine-native `cargo_crates` node of earlier Sindri releases ([decision](../../../docs/decisions/2026-12-07-cargo-crates-from-the-rust-plugin.md)).

## Pinning a released module

A workspace without these sources pins the module a release carries instead of building it. Releases of `plugin-rust` (tags `plugin-rust-v<version>`, from `2.0.0` on) carry `plugin-rust.wasm` and `plugin-rust.wasm.sha256`. Until `1.3.0` the library was `sync-rust`: its releases `sync-rust-v1.2.0` and `sync-rust-v1.3.0` carry `sync-rust.wasm` and `sync-rust.wasm.sha256`, earlier ones no assets ([decision 0222](../../../docs/decisions/0222-pinned-sync-resolver-modules.md)); the sha256 is the first word of the `.sha256` asset:

```kdl
// WORKSPACE.kdl
plugin "rust" url="https://github.com/mimiskelda/yggdrasil/releases/download/plugin-rust-v<version>/plugin-rust.wasm" sha256="<sha256>" {
    sync {
        include "**"
    }
}
```

Sindri fetches it into its CAS on first use, checks the sha256 and then works offline ([`sync`](../../../apps/sindri/README.md#sync)).

To move it to another release, run `sindri pin plugin rust <version> --from='https://github.com/mimiskelda/yggdrasil/releases/download/plugin-rust-v{}/plugin-rust.wasm'`: it checks the module against its `.sha256` and rewrites only `url=` and `sha256=` ([Sindri README, Pin](../../../apps/sindri/README.md#pin)).

## What it reads

`Cargo.toml` and `BUILD.kdl` files, the paths of `.rs` files, and whether the root `Cargo.lock` and `rustfmt.toml` exist. Deps come from `Cargo.toml` alone: `use` paths are not read, because Cargo already rejects an undeclared crate and warns about an unused one. The `.rs` files decide which targets a crate has and which files they own.

## Crates and targets

- **The workspace target:** `cargo_workspace "cargo-workspace"` in the root `BUILD.kdl`, created when missing, with `srcs` `Cargo.toml`, then `Cargo.lock` and `rustfmt.toml` when they exist. It groups the files every Rust action reads and defines the crate store.
- **A crate** is a directory with a `Cargo.toml` that has a `[package]` and that the root `Cargo.toml`'s `[workspace] members` globs name (and no `exclude` path covers). Without a root `[workspace]`, the resolver returns nothing.
- **The crate target** is named after the package. It is a `rust_static_library` when `[lib] crate-type` has `staticlib`, otherwise a `rust_library` when the crate has a library (`[lib]` or `src/lib.rs`). It provides `cargo:<package name>`.
- **A `rust_binary` per binary:** `src/main.rs` (named after the package), `src/bin/<name>.rs`, `src/bin/<name>/main.rs` (unless `autobins = false`) and each `[[bin]]`. A binary named after the package in a crate that also has a library is `<package>-bin`. Without a library, the binary named after the package provides `cargo:<package name>`. A binary not named after its package needs the rule's `package` attribute (and `<package>-bin` its `bin`), written by hand: `sync` writes only `srcs` and `deps`.
- **`rust_test "test"` and `rust_clippy "clippy"`** for every crate. They find their package from the `Cargo.toml` in their directory ([decision 0088](../../../docs/decisions/0088-rust-test-package-from-manifest.md)).
- **Other Rust targets** already in the crate's `BUILD.kdl` (a second `rust_static_library` for another `target`, a second `rust_clippy`) get the `srcs` and `deps` of their role: `rust_test` and `rust_clippy` those of the test target, the others those of the crate target. `rust_fmt` and `rust_fmt_check` targets stay hand-written, as `zig_fmt` and `zig_fmt_check` ones do.
- **The lockfile check:** every `cargo_lockfile` target in the root `BUILD.kdl` (or a created `cargo_lockfile "cargo-lock"`) depends on `//:cargo-workspace`, and its `srcs` cover every member's `Cargo.toml`, `build.rs` and `src/**/*.rs`, so it always covers the whole workspace. A glob such as `libs/rust/*/src/**/*.rs` stays while it matches; a crate outside it is added as `<dir>/src/**/*.rs`. It lists the files itself rather than depending on the crates' targets, because `rust_binary` and `rust_static_library` pass on their outputs, not their sources.
- **The prebuilt dependencies:** every `rust_deps` target in the root `BUILD.kdl` gets `srcs` listing each member's `Cargo.toml` by name and deps on `//:cargo-workspace` and `//:zig-cc-runtime`; its other attributes stay hand-written, and `sync` never creates one.
- Two targets of one crate with the same name (a binary called `test`) fail `sync`.

## Rules and skips

The plugin answers Sindri's `declare` request with the files it reads and every rule it can emit, so `sync` checks them against the workspace's rules before resolving ([Sindri README, Sync](../../../apps/sindri/README.md#sync)):

| Rule | Kind | Default name | When |
|:--|:--|:--|:--|
| `cargo_workspace` | required | `cargo-workspace` | the root Cargo workspace (its `Cargo.toml`, `Cargo.lock` and `rustfmt.toml`) |
| `rust_library` | required | the crate's name | every crate with a library |
| `rust_static_library` | default | the crate's name | every crate whose `[lib] crate-type` is `staticlib` |
| `rust_binary` | default | the binary's name | every binary of a crate |
| `rust_test` | default | `test` | every crate with a library or a binary |
| `rust_clippy` | default | `clippy` | every crate with a library or a binary |
| `cargo_lockfile` | default | `cargo-lock` | the root Cargo workspace, or each `cargo_lockfile` target the root `BUILD.kdl` declares |
| `rust_deps` | existing | | each `rust_deps` target the root `BUILD.kdl` declares |

A `skip` in the plugin's `sync` block stops `sync` from creating or maintaining a rule's targets, in the whole scope or in the package directories `in=` matches:

```kdl
plugin "rust" wasm="//libs/zig/plugin-rust:wasm" {
    sync {
        include "**"
        skip "rust_clippy"
        skip "rust_static_library" in="libs/rust/ffi/**"
    }
}
```

The plugin returns no target of a skipped rule in a skipped directory, created or already in a `BUILD.kdl` (such a target stays as written, untouched by `sync`), and no other target keeps a dep on one: with `rust_deps` skipped, no `rust_test`, `rust_clippy`, `rust_binary` or `rust_static_library` depends on `//:cargo-deps-*`. `cargo_workspace` and `rust_library` are required and cannot be skipped; use `exclude` to keep the plugin out of a directory. A `default` rule the workspace does not provide is skipped with a warning, an `existing` one silently.

## Files

| Target | Files (`srcs`) |
|:--|:--|
| crate target, binaries | `Cargo.toml`, `build.rs`, `src/**/*.rs` |
| `rust_test`, `rust_clippy` | the same, plus `tests/**/*.rs`, `benches/**/*.rs` and `examples/**/*.rs` |

A created target lists `Cargo.toml` and `build.rs` by name and globs the directories that have sources. A `.rs` file below a nested `Cargo.toml` belongs to that manifest's crate, not to the one above. Any other file a crate reads (`include_str!` data, a `README.md` doc) is marked `(keep)` in `srcs`.

## Deps

Every Rust target depends on `//:cargo-workspace` (the `cargo_workspace` target, through which it gets the crate store) and `//:zig-cc-runtime` (the prebuilt `zig cc` runtime, [decision 0096](../../../docs/decisions/0096-prebuilt-zig-cc-runtime.md)); the lockfile check depends only on `//:cargo-workspace`, and the `cargo_workspace` target on nothing. A `rust_test` also depends on `//:cargo-deps-test`, a `rust_clippy` on `//:cargo-deps-clippy`, and a `rust_binary` or `rust_static_library` on `//:cargo-deps-release`, each only when the root `BUILD.kdl` declares it: the `rust_deps` targets holding the prebuilt crates.io dependencies of that profile ([decision 0144](../../../docs/decisions/0144-prebuilt-cargo-dependencies.md)). A `rust_library` gets none, because its DefaultInfo passes its deps' files on to its dependents.

| Dependency | Dep |
|:--|:--|
| `x = { path = "../x" }`, `y = { path = "../x", package = "x" }` | `{"import": "cargo:x"}`: the crate target of the workspace crate at that path, named by its real package name |
| `x.workspace = true`, `x = { workspace = true }` | the same, through the root `[workspace.dependencies]` entry's `path` |
| `serde = "1"`, `serde = { version = "1" }`, a `workspace = true` registry crate | none: crates.io crates come from the [crate store](#the-crate-store) |
| a path outside the workspace's crates | none |

`[dependencies]` and `[build-dependencies]` go on every target of the crate, `[dev-dependencies]` only on `rust_test` and `rust_clippy`, and the same tables under `[target.<cfg>]` count too. `workspace = true` with no matching `[workspace.dependencies]` entry fails `sync`.

## Build and test

```sh
./sindri run //libs/zig/plugin-rust:test        # unit tests (native)
./sindri build //libs/zig/plugin-rust:wasm      # the module, sindri-out/libs/zig/plugin-rust/plugin-rust.wasm
./sindri run //libs/zig/plugin-rust:fmt-check
./sindri run //libs/zig/plugin-rust:sync-test   # sync --check and sync with the module on a temporary Cargo workspace
```

- `src/toml.zig`: the TOML parser for `Cargo.toml`.
- `src/resolve.zig`: the workspace target, crates, targets and deps.
- `src/cargo_lock.zig`: the `Cargo.lock` parser.
- `src/store.zig`: the crate store (store protocol 3).
- `src/root.zig`: the JSON protocol of `sindri_plugin` and `sindri_resolve`.
- `src/wasm.zig`: the exports Sindri calls, through [sindri-plugin](../sindri-plugin/README.md).
