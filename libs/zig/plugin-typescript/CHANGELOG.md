# Changelog

## [4.1.0](https://github.com/mimiskelda/yggdrasil/compare/plugin-typescript-v4.0.0...plugin-typescript-v4.1.0) (2026-12-15)


### Features

* **sindri-plugin:** share the sync request handler, one error wording in every plugin ([#205](https://github.com/mimiskelda/yggdrasil/issues/205)) ([5bc0f70](https://github.com/mimiskelda/yggdrasil/commit/5bc0f700a1e178604d6e71de041ed5e9a54e50cf))

## [4.0.0](https://github.com/mimiskelda/yggdrasil/compare/plugin-typescript-v3.0.0...plugin-typescript-v4.0.0) (2026-12-10)


### ⚠ BREAKING CHANGES

* **sindri:** delete every `store` child of a WORKSPACE.kdl `plugin` node and let its owning target define the store (go_workspace, cargo_workspace, bun_workspace, terraform_module or plugin_store); request it as role plus label. Rules may no longer name a store in `toolchains`. Plugins must speak sync 3, store 4 and affected 3 (`sdk.store.onlyLockfile` lost its name parameter); re-pin url=/sha256= plugins. A repin of any plugin is now a global --affected change.
* **sindri:** replace WORKSPACE.kdl `store "bun_packages"` with a `bun_workspace` target (sync writes it when the root's package.json, bun.lock and bunfig.toml are in the typescript plugin's sync scope), and add `affected "bun.lock" "package.json"` to the typescript plugin to keep the narrowing. Installing Bun targets must reach a bun_workspace through deps. Bun actions' keys change. --output=json drops affected.bun_inputs; an unattributable lock change affects every reader instead of every target. ts_library always returns BunWorkspaceInfo.
* **sindri:** `store "x" lockfile="a" { lockfile "b" }` must be written `store "x" { lockfile "a" "b" }`.
* **sindri:** Sindri speaks only sync protocol 2, so Sindri and every sync plugin (plugin-go, plugin-rust, plugin-terraform, plugin-typescript) must be released and pinned together. `sindri sync` needs a rules source (rules_dir, a rules archive or --rules-dir), and no longer writes a default target whose rule the workspace lacks.
* **build-rules:** zig_fmt_check is a cached action and no longer passes arguments after -- to zig fmt; go_test no longer outputs NAME.log; a go_workspace store or terraform_validate providers name that WORKSPACE.kdl could not declare is rejected by the rule.
* **sindri:** plugins that offer store protocol 2 no longer load.

### Features

* **build-rules:** align go_test, zig_fmt_check and name checks with the other rules ([#151](https://github.com/mimiskelda/yggdrasil/issues/151)) ([15fefb9](https://github.com/mimiskelda/yggdrasil/commit/15fefb936201480ba1543b67424315ba51b1bad0))
* **sindri:** a bun_workspace target defines the Bun package store, and the typescript plugin narrows bun.lock changes ([#179](https://github.com/mimiskelda/yggdrasil/issues/179)) ([3b33a02](https://github.com/mimiskelda/yggdrasil/commit/3b33a02bc7987b49db1ed3b0e120f0c6a94bb9f6))
* **sindri:** store protocol 3 and a Go module store plugin ([#122](https://github.com/mimiskelda/yggdrasil/issues/122)) ([15bbd64](https://github.com/mimiskelda/yggdrasil/commit/15bbd64f731d00c8ab81e24f456421dbf7b5e4c5))
* **sindri:** sync plugins declare their rules, and the workspace can skip them ([#172](https://github.com/mimiskelda/yggdrasil/issues/172)) ([9767629](https://github.com/mimiskelda/yggdrasil/commit/9767629e2be9fcf26fe86830c28020a17f416852))
* **sindri:** WORKSPACE.kdl declares no stores; drop the store name from the sync, store and affected protocols ([#180](https://github.com/mimiskelda/yggdrasil/issues/180)) ([1128d73](https://github.com/mimiskelda/yggdrasil/commit/1128d73e16f9b5191ee3cbd05ecc2a7293cfc01f))


### Code Refactoring

* **sindri:** a store names every lock file in one lockfile child node ([#174](https://github.com/mimiskelda/yggdrasil/issues/174)) ([3415aba](https://github.com/mimiskelda/yggdrasil/commit/3415aba98bce79adfa9a48edc66a7c503ca53f58))

## [3.0.0](https://github.com/mimiskelda/yggdrasil/compare/plugin-typescript-v2.0.0...plugin-typescript-v3.0.0) (2026-12-08)


### ⚠ BREAKING CHANGES

* **sindri:** plugins offering store protocol 1 no longer work with this Sindri; they must answer "protocol": 2 and advertise "store": 2.

### Features

* **sindri:** bun_packages becomes a store of the typescript plugin ([#89](https://github.com/mimiskelda/yggdrasil/issues/89)) ([6ed79c7](https://github.com/mimiskelda/yggdrasil/commit/6ed79c7f3279532487d317b04e2dd68575ef6dba))

## 2.0.0 (2026-12-08)


### ⚠ BREAKING CHANGES

* the plugin modules are released under new tags and asset names. Releases are tagged plugin-<lang>-v<version> (from 2.0.0) instead of sync-<lang>-v<version>, and carry plugin-<lang>.wasm and plugin-<lang>.wasm.sha256 instead of sync-<lang>.wasm and sync-<lang>.wasm.sha256. A workspace that pins a module by URL must change it to https://github.com/mimiskelda/yggdrasil/releases/download/plugin-<lang>-v<version>/plugin-<lang>.wasm and the --from template of sindri pin plugin to .../plugin-<lang>-v{}/plugin-<lang>.wasm. Existing sync-<lang> releases and their assets stay where they are. In this repository the build labels are now //libs/zig/plugin-<lang>:wasm.

### Miscellaneous Chores

* rename sync-&lt;lang&gt; libraries to plugin-&lt;lang&gt; ([#54](https://github.com/mimiskelda/yggdrasil/issues/54)) ([8638236](https://github.com/mimiskelda/yggdrasil/commit/8638236d939f66f8763a52954c70a8458d8cd70f))

## [1.5.0](https://github.com/mimiskelda/yggdrasil/compare/sync-typescript-v1.4.0...sync-typescript-v1.5.0) (2026-12-07)


### Features

* **sindri:** bump rules and resolver pins with sindri pin ([#19](https://github.com/mimiskelda/yggdrasil/issues/19)) ([db3652a](https://github.com/mimiskelda/yggdrasil/commit/db3652afe0448742677a2c956542cc75be329a75))

## [1.4.0](https://github.com/mimiskelda/yggdrasil/compare/sync-typescript-v1.3.0...sync-typescript-v1.4.0) (2026-12-06)


### Features

* **sindri:** pin sync resolver modules by url and sha256 and publish them with their releases ([#11](https://github.com/mimiskelda/yggdrasil/issues/11)) ([16d5ba3](https://github.com/mimiskelda/yggdrasil/commit/16d5ba377db47024044f2594685e765fdef2bc5b))

## [1.3.0](https://github.com/mimiskelda/hoddmimir/compare/sync-typescript-v1.2.0...sync-typescript-v1.3.0) (2026-12-04)


### Features

* **sindri:** built-in behaviours CheckInfo, FixInfo, PublishInfo, ServeInfo and split check-mode rules ([#565](https://github.com/mimiskelda/hoddmimir/issues/565)) ([7b1a246](https://github.com/mimiskelda/hoddmimir/commit/7b1a24635c079ffa32aadb47babbc2d5f4c06095))
* **sindri:** retire the manual, ci= and all-packages tags for providers ([#611](https://github.com/mimiskelda/hoddmimir/issues/611)) ([7ca946a](https://github.com/mimiskelda/hoddmimir/commit/7ca946acab10054135504aa0c1aa01bc05c72474))

## [1.2.0](https://github.com/mimiskelda/hoddmimir/compare/sync-typescript-v1.1.0...sync-typescript-v1.2.0) (2026-12-02)


### Features

* **build-rules:** run zig_test as a cached action seeded by a zig_cache archive ([#509](https://github.com/mimiskelda/hoddmimir/issues/509)) ([69b38d8](https://github.com/mimiskelda/hoddmimir/commit/69b38d8fc600c53495b655e5e4c87ea71901d16b))


### Performance Improvements

* **sindri:** sync builds its resolvers through the remote cache, together, seeded ([#546](https://github.com/mimiskelda/hoddmimir/issues/546)) ([6e950ac](https://github.com/mimiskelda/hoddmimir/commit/6e950acc08eb59e531c73a4cc2e6d065980e806c))

## [1.1.0](https://github.com/mimiskelda/hoddmimir/compare/sync-typescript-v1.0.0...sync-typescript-v1.1.0) (2026-11-30)


### Features

* **sindri:** keep the srcs of existing targets in line with the resolver in sync ([#367](https://github.com/mimiskelda/hoddmimir/issues/367)) ([59ad0aa](https://github.com/mimiskelda/hoddmimir/commit/59ad0aad44ae397e99cc27674da976b42937774b))
* **sindri:** skip node_modules/ and directory symlinks in globs, add glob excludes ([#366](https://github.com/mimiskelda/hoddmimir/issues/366)) ([1b0cf32](https://github.com/mimiskelda/hoddmimir/commit/1b0cf32b5d191d10749c47868c1127b50679672e))
* **sync-typescript:** derive deps for targets that name TypeScript no library owns ([#370](https://github.com/mimiskelda/hoddmimir/issues/370)) ([03f9770](https://github.com/mimiskelda/hoddmimir/commit/03f9770ccc7d6998170563800d8bc2b9a166234a)), closes [#319](https://github.com/mimiskelda/hoddmimir/issues/319)

## 1.0.0 (2026-11-29)


### Features

* **sync-typescript:** add the TypeScript resolver for sindri sync ([#320](https://github.com/mimiskelda/hoddmimir/issues/320)) ([8c2e79d](https://github.com/mimiskelda/hoddmimir/commit/8c2e79d63d8fd819d7eddd681f5692220a210dad))
