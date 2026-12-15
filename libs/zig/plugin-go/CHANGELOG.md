# Changelog

## [2.2.0](https://github.com/mimiskelda/yggdrasil/compare/plugin-go-v2.1.0...plugin-go-v2.2.0) (2026-12-15)


### Features

* **sindri-plugin:** share the sync request handler, one error wording in every plugin ([#205](https://github.com/mimiskelda/yggdrasil/issues/205)) ([5bc0f70](https://github.com/mimiskelda/yggdrasil/commit/5bc0f700a1e178604d6e71de041ed5e9a54e50cf))

## [2.1.0](https://github.com/mimiskelda/yggdrasil/compare/plugin-go-v2.0.0...plugin-go-v2.1.0) (2026-12-14)


### Features

* **plugin-go:** keep srcs of embedding and hand-written Go targets in line ([#193](https://github.com/mimiskelda/yggdrasil/issues/193)) ([1016049](https://github.com/mimiskelda/yggdrasil/commit/1016049647701a6d2aa234f76dfeda8a4ea0175c))

## [2.0.0](https://github.com/mimiskelda/yggdrasil/compare/plugin-go-v1.0.0...plugin-go-v2.0.0) (2026-12-14)


### ⚠ BREAKING CHANGES

* **build-rules:** Go targets need the new plugin-go and a fresh `./sindri sync` (go_third_party targets and deps). Every Go package a target imports must be a go_library: a generated Go package kept as a filegroup must move to a buf_generate pattern tree `go/*` with sync deriving its go_library. See the build-rules README, "Migrating across a breaking release".

### Features

* **build-rules:** compile each Go package once through the CAS ([#191](https://github.com/mimiskelda/yggdrasil/issues/191)) ([9117b9c](https://github.com/mimiskelda/yggdrasil/commit/9117b9c7efc6640d1f437ba44dd7fc3b63cd8405))

## 1.0.0 (2026-12-10)


### ⚠ BREAKING CHANGES

* **sindri:** delete every `store` child of a WORKSPACE.kdl `plugin` node and let its owning target define the store (go_workspace, cargo_workspace, bun_workspace, terraform_module or plugin_store); request it as role plus label. Rules may no longer name a store in `toolchains`. Plugins must speak sync 3, store 4 and affected 3 (`sdk.store.onlyLockfile` lost its name parameter); re-pin url=/sha256= plugins. A repin of any plugin is now a global --affected change.
* **sindri:** remove `store` from go_workspace targets and the Go `store` nodes from WORKSPACE.kdl (a store named go_modules now conflicts with the go_modules role). GoWorkspaceInfo.store carries a label. Go actions request the store under `stores`, so their keys change. plugin-go sync answers carry no attrs. A rule that sets the store output must declare StoreInfo for --affected to learn it.
* **sindri:** Sindri speaks rule protocol 5 only, so rules pinned for protocol 4 must be updated. Every wasm="//label" plugin is now built before a build, not only the ones that serve a WORKSPACE.kdl store.
* **sindri:** `store "x" lockfile="a" { lockfile "b" }` must be written `store "x" { lockfile "a" "b" }`.
* **sindri:** Sindri speaks only sync protocol 2, so Sindri and every sync plugin (plugin-go, plugin-rust, plugin-terraform, plugin-typescript) must be released and pinned together. `sindri sync` needs a rules source (rules_dir, a rules archive or --rules-dir), and no longer writes a default target whose rule the workspace lacks.
* **sindri:** Sindri speaks affected protocol 2 only; plugins offering affected protocol 1 fall back. The go_deps and go_deps_check rules are removed from the build rules, and plugin-go no longer creates go-deps targets or reads sindri-go-deps.json.
* **sindri:** plugins that offer store protocol 2 no longer load.

### Features

* Go sync, rules and per-package --affected narrowing ([#127](https://github.com/mimiskelda/yggdrasil/issues/127)) ([62e8b90](https://github.com/mimiskelda/yggdrasil/commit/62e8b90f215ded7e4a85722bac90fae23b8d7d97))
* **sindri:** --affected learns target-defined stores, and Go moves to them ([#176](https://github.com/mimiskelda/yggdrasil/issues/176)) ([78eadae](https://github.com/mimiskelda/yggdrasil/commit/78eadaed89e8ddf4d82a99f1093c8e20d1d2e72d))
* **sindri:** affected plugins read their own store; Go narrows from it without a committed map ([#129](https://github.com/mimiskelda/yggdrasil/issues/129)) ([f5927cb](https://github.com/mimiskelda/yggdrasil/commit/f5927cba9c9677dce854962a3aed72844e52b5b6))
* **sindri:** store protocol 3 and a Go module store plugin ([#122](https://github.com/mimiskelda/yggdrasil/issues/122)) ([15bbd64](https://github.com/mimiskelda/yggdrasil/commit/15bbd64f731d00c8ab81e24f456421dbf7b5e4c5))
* **sindri:** sync plugins declare their rules, and the workspace can skip them ([#172](https://github.com/mimiskelda/yggdrasil/issues/172)) ([9767629](https://github.com/mimiskelda/yggdrasil/commit/9767629e2be9fcf26fe86830c28020a17f416852))
* **sindri:** targets define plugin stores, requested by role and label (rule protocol 5) ([#175](https://github.com/mimiskelda/yggdrasil/issues/175)) ([323b901](https://github.com/mimiskelda/yggdrasil/commit/323b9018ad13efdb3ca892b0d79a0f36bad80139))
* **sindri:** WORKSPACE.kdl declares no stores; drop the store name from the sync, store and affected protocols ([#180](https://github.com/mimiskelda/yggdrasil/issues/180)) ([1128d73](https://github.com/mimiskelda/yggdrasil/commit/1128d73e16f9b5191ee3cbd05ecc2a7293cfc01f))


### Code Refactoring

* **sindri:** a store names every lock file in one lockfile child node ([#174](https://github.com/mimiskelda/yggdrasil/issues/174)) ([3415aba](https://github.com/mimiskelda/yggdrasil/commit/3415aba98bce79adfa9a48edc66a7c503ca53f58))
