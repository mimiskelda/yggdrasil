# Changelog

## [4.1.0](https://github.com/mimiskelda/yggdrasil/compare/plugin-rust-v4.0.0...plugin-rust-v4.1.0) (2026-12-15)


### Features

* **sindri-plugin:** share the sync request handler, one error wording in every plugin ([#205](https://github.com/mimiskelda/yggdrasil/issues/205)) ([5bc0f70](https://github.com/mimiskelda/yggdrasil/commit/5bc0f700a1e178604d6e71de041ed5e9a54e50cf))

## [4.0.0](https://github.com/mimiskelda/yggdrasil/compare/plugin-rust-v3.1.0...plugin-rust-v4.0.0) (2026-12-10)


### ⚠ BREAKING CHANGES

* **sindri:** delete every `store` child of a WORKSPACE.kdl `plugin` node and let its owning target define the store (go_workspace, cargo_workspace, bun_workspace, terraform_module or plugin_store); request it as role plus label. Rules may no longer name a store in `toolchains`. Plugins must speak sync 3, store 4 and affected 3 (`sdk.store.onlyLockfile` lost its name parameter); re-pin url=/sha256= plugins. A repin of any plugin is now a global --affected change.
* **rules:** replace the root `filegroup "cargo-workspace"` with `cargo_workspace "cargo-workspace"` (or run `sindri sync`, which now writes it) and remove `store "cargo_crates"` from the `plugin "rust"` node of WORKSPACE.kdl (a store named cargo_crates now conflicts with the role). Cargo actions fail at analysis without exactly one direct dep providing CargoWorkspaceInfo, and request the store under `stores`, not `toolchains`, so their keys change. sr.rust.crate_store is removed and sr.rust.toolchains no longer lists cargo_crates. The plugin-rust sync needs the cargo_workspace rule and reads the root Cargo.lock and rustfmt.toml.
* **sindri:** `store "x" lockfile="a" { lockfile "b" }` must be written `store "x" { lockfile "a" "b" }`.
* **sindri:** Sindri speaks only sync protocol 2, so Sindri and every sync plugin (plugin-go, plugin-rust, plugin-terraform, plugin-typescript) must be released and pinned together. `sindri sync` needs a rules source (rules_dir, a rules archive or --rules-dir), and no longer writes a default target whose rule the workspace lacks.
* **build-rules:** zig_fmt_check is a cached action and no longer passes arguments after -- to zig fmt; go_test no longer outputs NAME.log; a go_workspace store or terraform_validate providers name that WORKSPACE.kdl could not declare is rejected by the rule.
* **sindri:** plugins that offer store protocol 2 no longer load.

### Features

* **build-rules:** align go_test, zig_fmt_check and name checks with the other rules ([#151](https://github.com/mimiskelda/yggdrasil/issues/151)) ([15fefb9](https://github.com/mimiskelda/yggdrasil/commit/15fefb936201480ba1543b67424315ba51b1bad0))
* **rules:** Rust moves to target-defined stores with a cargo_workspace rule ([#178](https://github.com/mimiskelda/yggdrasil/issues/178)) ([8e5e685](https://github.com/mimiskelda/yggdrasil/commit/8e5e685c2f3bfe15c136b5dda1d89ba1ee1d934b))
* **sindri:** store protocol 3 and a Go module store plugin ([#122](https://github.com/mimiskelda/yggdrasil/issues/122)) ([15bbd64](https://github.com/mimiskelda/yggdrasil/commit/15bbd64f731d00c8ab81e24f456421dbf7b5e4c5))
* **sindri:** sync plugins declare their rules, and the workspace can skip them ([#172](https://github.com/mimiskelda/yggdrasil/issues/172)) ([9767629](https://github.com/mimiskelda/yggdrasil/commit/9767629e2be9fcf26fe86830c28020a17f416852))
* **sindri:** WORKSPACE.kdl declares no stores; drop the store name from the sync, store and affected protocols ([#180](https://github.com/mimiskelda/yggdrasil/issues/180)) ([1128d73](https://github.com/mimiskelda/yggdrasil/commit/1128d73e16f9b5191ee3cbd05ecc2a7293cfc01f))


### Code Refactoring

* **sindri:** a store names every lock file in one lockfile child node ([#174](https://github.com/mimiskelda/yggdrasil/issues/174)) ([3415aba](https://github.com/mimiskelda/yggdrasil/commit/3415aba98bce79adfa9a48edc66a7c503ca53f58))

## [3.1.0](https://github.com/mimiskelda/yggdrasil/compare/plugin-rust-v3.0.0...plugin-rust-v3.1.0) (2026-12-09)


### Features

* **ci:** Debug Sindri for branch checks; fixture tests share the outer store ([#106](https://github.com/mimiskelda/yggdrasil/issues/106)) ([1762098](https://github.com/mimiskelda/yggdrasil/commit/17620983a23e917ee59242bff854e70b796066f3))
* **sindri:** run run steps in the scheduler, beside the actions ([#108](https://github.com/mimiskelda/yggdrasil/issues/108)) ([1b9bde8](https://github.com/mimiskelda/yggdrasil/commit/1b9bde8603cb0809da5ee48a585118f12b0b9e44))

## [3.0.0](https://github.com/mimiskelda/yggdrasil/compare/plugin-rust-v2.0.0...plugin-rust-v3.0.0) (2026-12-08)


### ⚠ BREAKING CHANGES

* **sindri:** the module now exports sindri_plugin and offers store protocol 2, which a Sindri without plugin store protocol 2 refuses.

### Features

* **sindri:** cargo_crates becomes a store of the rust plugin ([#92](https://github.com/mimiskelda/yggdrasil/issues/92)) ([31d8be4](https://github.com/mimiskelda/yggdrasil/commit/31d8be48b5e78222c8d001f3af11ad73b7e1fa5b))

## 2.0.0 (2026-12-08)


### ⚠ BREAKING CHANGES

* the plugin modules are released under new tags and asset names. Releases are tagged plugin-<lang>-v<version> (from 2.0.0) instead of sync-<lang>-v<version>, and carry plugin-<lang>.wasm and plugin-<lang>.wasm.sha256 instead of sync-<lang>.wasm and sync-<lang>.wasm.sha256. A workspace that pins a module by URL must change it to https://github.com/mimiskelda/yggdrasil/releases/download/plugin-<lang>-v<version>/plugin-<lang>.wasm and the --from template of sindri pin plugin to .../plugin-<lang>-v{}/plugin-<lang>.wasm. Existing sync-<lang> releases and their assets stay where they are. In this repository the build labels are now //libs/zig/plugin-<lang>:wasm.

### Miscellaneous Chores

* rename sync-&lt;lang&gt; libraries to plugin-&lt;lang&gt; ([#54](https://github.com/mimiskelda/yggdrasil/issues/54)) ([8638236](https://github.com/mimiskelda/yggdrasil/commit/8638236d939f66f8763a52954c70a8458d8cd70f))

## [1.3.0](https://github.com/mimiskelda/yggdrasil/compare/sync-rust-v1.2.0...sync-rust-v1.3.0) (2026-12-07)


### Features

* **sindri:** bump rules and resolver pins with sindri pin ([#19](https://github.com/mimiskelda/yggdrasil/issues/19)) ([db3652a](https://github.com/mimiskelda/yggdrasil/commit/db3652afe0448742677a2c956542cc75be329a75))

## [1.2.0](https://github.com/mimiskelda/yggdrasil/compare/sync-rust-v1.1.0...sync-rust-v1.2.0) (2026-12-06)


### Features

* **sindri:** pin sync resolver modules by url and sha256 and publish them with their releases ([#11](https://github.com/mimiskelda/yggdrasil/issues/11)) ([16d5ba3](https://github.com/mimiskelda/yggdrasil/commit/16d5ba377db47024044f2594685e765fdef2bc5b))

## [1.1.0](https://github.com/mimiskelda/hoddmimir/compare/sync-rust-v1.0.0...sync-rust-v1.1.0) (2026-12-04)


### Features

* **build-rules:** prebuild crates.io dependencies once per action kind (rust_deps) ([#745](https://github.com/mimiskelda/hoddmimir/issues/745)) ([c2014c4](https://github.com/mimiskelda/hoddmimir/commit/c2014c4434d5b66bf289e387417f3f9eed8dfde6))
* **sindri:** built-in behaviours CheckInfo, FixInfo, PublishInfo, ServeInfo and split check-mode rules ([#565](https://github.com/mimiskelda/hoddmimir/issues/565)) ([7b1a246](https://github.com/mimiskelda/hoddmimir/commit/7b1a24635c079ffa32aadb47babbc2d5f4c06095))
* **sindri:** retire the manual, ci= and all-packages tags for providers ([#611](https://github.com/mimiskelda/hoddmimir/issues/611)) ([7ca946a](https://github.com/mimiskelda/hoddmimir/commit/7ca946acab10054135504aa0c1aa01bc05c72474))

## 1.0.0 (2026-12-02)


### Features

* **build-rules:** run zig_test as a cached action seeded by a zig_cache archive ([#509](https://github.com/mimiskelda/hoddmimir/issues/509)) ([69b38d8](https://github.com/mimiskelda/hoddmimir/commit/69b38d8fc600c53495b655e5e4c87ea71901d16b))
* **sync-rust:** a sindri sync resolver that derives Rust targets from Cargo.toml ([#469](https://github.com/mimiskelda/hoddmimir/issues/469)) ([cbf730e](https://github.com/mimiskelda/hoddmimir/commit/cbf730e7e0ede4163e0d2e33818e523dc61c40d6))


### Performance Improvements

* **build-rules:** Rust actions unpack a prebuilt zig cc runtime ([#496](https://github.com/mimiskelda/hoddmimir/issues/496)) ([d9108e5](https://github.com/mimiskelda/hoddmimir/commit/d9108e5fc5182a72c767c872f6b9f2f879c21288)), closes [#484](https://github.com/mimiskelda/hoddmimir/issues/484)
* **sindri:** sync builds its resolvers through the remote cache, together, seeded ([#546](https://github.com/mimiskelda/hoddmimir/issues/546)) ([6e950ac](https://github.com/mimiskelda/hoddmimir/commit/6e950acc08eb59e531c73a4cc2e6d065980e806c))
