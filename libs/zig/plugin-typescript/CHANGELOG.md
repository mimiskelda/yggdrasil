# Changelog

## [3.0.0](https://github.com/mimiskelda/yggdrasil/compare/plugin-typescript-v2.0.0...plugin-typescript-v3.0.0) (2026-12-08)


### ⚠ BREAKING CHANGES

* the plugin modules are released under new tags and asset names. Releases are tagged plugin-<lang>-v<version> (from 2.0.0) instead of sync-<lang>-v<version>, and carry plugin-<lang>.wasm and plugin-<lang>.wasm.sha256 instead of sync-<lang>.wasm and sync-<lang>.wasm.sha256. A workspace that pins a module by URL must change it to https://github.com/mimiskelda/yggdrasil/releases/download/plugin-<lang>-v<version>/plugin-<lang>.wasm and the --from template of sindri pin plugin to .../plugin-<lang>-v{}/plugin-<lang>.wasm. Existing sync-<lang> releases and their assets stay where they are. In this repository the build labels are now //libs/zig/plugin-<lang>:wasm.

### Miscellaneous Chores

* rename sync-&lt;lang&gt; libraries to plugin-&lt;lang&gt; ([#54](https://github.com/mimiskelda/yggdrasil/issues/54)) ([8638236](https://github.com/mimiskelda/yggdrasil/commit/8638236d939f66f8763a52954c70a8458d8cd70f))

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
