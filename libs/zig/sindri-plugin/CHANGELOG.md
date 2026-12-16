# Changelog

## [1.2.0](https://github.com/mimiskelda/yggdrasil/compare/sindri-plugin-v1.1.0...sindri-plugin-v1.2.0) (2026-12-15)


### Features

* **sindri-plugin:** share the sync request handler, one error wording in every plugin ([#205](https://github.com/mimiskelda/yggdrasil/issues/205)) ([5bc0f70](https://github.com/mimiskelda/yggdrasil/commit/5bc0f700a1e178604d6e71de041ed5e9a54e50cf))

## [1.1.0](https://github.com/mimiskelda/yggdrasil/compare/sindri-plugin-v1.0.0...sindri-plugin-v1.1.0) (2026-12-14)


### Features

* **plugin-go:** keep srcs of embedding and hand-written Go targets in line ([#193](https://github.com/mimiskelda/yggdrasil/issues/193)) ([1016049](https://github.com/mimiskelda/yggdrasil/commit/1016049647701a6d2aa234f76dfeda8a4ea0175c))

## 1.0.0 (2026-12-10)


### ⚠ BREAKING CHANGES

* **sindri:** delete every `store` child of a WORKSPACE.kdl `plugin` node and let its owning target define the store (go_workspace, cargo_workspace, bun_workspace, terraform_module or plugin_store); request it as role plus label. Rules may no longer name a store in `toolchains`. Plugins must speak sync 3, store 4 and affected 3 (`sdk.store.onlyLockfile` lost its name parameter); re-pin url=/sha256= plugins. A repin of any plugin is now a global --affected change.
* **sindri:** Sindri speaks only sync protocol 2, so Sindri and every sync plugin (plugin-go, plugin-rust, plugin-terraform, plugin-typescript) must be released and pinned together. `sindri sync` needs a rules source (rules_dir, a rules archive or --rules-dir), and no longer writes a default target whose rule the workspace lacks.

### Features

* **sindri:** sync plugins declare their rules, and the workspace can skip them ([#172](https://github.com/mimiskelda/yggdrasil/issues/172)) ([9767629](https://github.com/mimiskelda/yggdrasil/commit/9767629e2be9fcf26fe86830c28020a17f416852))
* **sindri:** WORKSPACE.kdl declares no stores; drop the store name from the sync, store and affected protocols ([#180](https://github.com/mimiskelda/yggdrasil/issues/180)) ([1128d73](https://github.com/mimiskelda/yggdrasil/commit/1128d73e16f9b5191ee3cbd05ecc2a7293cfc01f))
