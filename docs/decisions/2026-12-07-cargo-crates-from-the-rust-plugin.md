# Cargo crates from the rust plugin's store

- Status: Accepted
- Date: 2026-12-07
- Supersedes: [0083](0083-rust-in-sindri.md) (decision 4's engine-native `cargo_crates` node, its parser in Sindri and its key, and the platform-independent store key of its Consequences; the store's layout, its crates.io-only sources and the offline Cargo flags stay), [0087](0087-cargo-crates-no-index.md) (the store's CAS lookup and the fetch code it shared with the Bun store, as engine code; the no-index rule stays, now for every sha256-pinned plugin archive)

## Context

Sindri parsed `Cargo.lock` and filled the Cargo crate store itself (`cargo_lock.zig`, `cargo_store.zig`; [0083](0083-rust-in-sindri.md), decision 4). [`2026-12-07-sindri-plugins-sync-and-store`](2026-12-07-sindri-plugins-sync-and-store.md) gave plugins a `store` capability so that ecosystems stop growing the engine, and planned to move `bun_packages` and `cargo_crates` onto plugins as follow-ups. [`2026-12-07-bun-packages-from-the-typescript-plugin`](2026-12-07-bun-packages-from-the-typescript-plugin.md) moved Bun's store and added store protocol 2. Moving Cargo's is hoddmimir issue 1076, which also asked that the fetch-and-verify loop the Cargo store and the plugin store each had be left once.

## Decision

- **The store comes from `libs/zig/plugin-rust`**: `plugin "rust" wasm="//libs/zig/plugin-rust:wasm" { sync {...}; store "cargo_crates" lockfile="Cargo.lock"; store "sindri_cargo_fixture" lockfile="apps/sindri/testdata/cargo-crates/Cargo.lock" }`. The rules and `//apps/sindri:cargo-crates-fixture` still request the stores by those names.
- **Same tree.** The plugin returns one archive per crates.io crate: `https://static.crates.io/crates/<name>/<name>-<version>.crate`, pinned by the lock's `checksum` as `sha256`, `tar_gz`, `strip_components` 1, `normalize`, dest `<name>-<version>`. The `.cargo-checksum.json` of `{"files":{},"package":"<checksum>"}` is a plan file inside that dest, which store protocol 2 allows. The tree Sindri builds is the engine-native store's, file for file (661 entries and the same tree digest for the root `Cargo.lock`, 576 for the fixture lock, on darwin-arm64). The store stays read-only.
- **Hard break.** A `cargo_crates` node fails to load, printing the `plugin "rust"` node (a released `plugin-rust-v<version>/plugin-rust.wasm` with its sha256) with the `store` line to write instead, worded as the `bun_packages` error; the loader shares one helper for both.
- **One fetch-and-verify path.** With `cargo_store.zig` gone, every store download goes through `package_store.openPinned` (CAS lookup by sha256, re-check, retried pinned fetch), called only from `plugin_store.zig`.
- **The key is a plugin store key.** It covers the module's sha256, the store name, the lockfile's sha256 and the execution platform. The crates do not depend on the platform, but a separate platform-free key for one plugin would special-case the engine again.
- **`--affected` does not change.** The engine never diffed `Cargo.lock`; a lockfile change reaches the Rust targets through the `srcs` of `//:cargo-workspace`, as before.

## Alternatives rejected

- **Keeping the native store beside the plugin store.** Two implementations of one layout would drift, and the engine would keep a Cargo parser, which the plugin design set out to remove; this is the same reason the Bun record gives.

## Consequences

- The store's key domain changes and now includes the platform, so the first build after this rebuilds every action that requests `cargo_crates` or `sindri_cargo_fixture` once, and each execution platform gets its own copy of the store.
- `apps/sindri/src` has no Cargo code for the store; only the loader's error names `cargo_crates`.
- Changing the store's behaviour means changing the plugin, which changes the module's sha256 and so the store's key.

## Links

- hoddmimir issue 1076, hoddmimir issue 1049
- `libs/zig/plugin-rust/src/store.zig`, `apps/sindri/src/engine/plugin_store.zig`, `apps/sindri/src/engine/package_store.zig`, `apps/sindri/src/loader/workspace.zig`
- [`apps/sindri/README.md`](../../apps/sindri/README.md) (Cargo crates, Store capability), [`libs/zig/plugin-rust/README.md`](../../libs/zig/plugin-rust/README.md) (The `cargo_crates` store)
