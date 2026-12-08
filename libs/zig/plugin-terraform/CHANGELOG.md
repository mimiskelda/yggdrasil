# Changelog

## [3.0.0](https://github.com/mimiskelda/yggdrasil/compare/plugin-terraform-v2.0.0...plugin-terraform-v3.0.0) (2026-12-08)


### ⚠ BREAKING CHANGES

* the plugin modules are released under new tags and asset names. Releases are tagged plugin-<lang>-v<version> (from 2.0.0) instead of sync-<lang>-v<version>, and carry plugin-<lang>.wasm and plugin-<lang>.wasm.sha256 instead of sync-<lang>.wasm and sync-<lang>.wasm.sha256. A workspace that pins a module by URL must change it to https://github.com/mimiskelda/yggdrasil/releases/download/plugin-<lang>-v<version>/plugin-<lang>.wasm and the --from template of sindri pin plugin to .../plugin-<lang>-v{}/plugin-<lang>.wasm. Existing sync-<lang> releases and their assets stay where they are. In this repository the build labels are now //libs/zig/plugin-<lang>:wasm.

### Features

* **plugin-terraform:** offline Terraform / OpenTofu providers from .terraform.lock.hcl through a plugin store ([#59](https://github.com/mimiskelda/yggdrasil/issues/59)) ([7f29f6c](https://github.com/mimiskelda/yggdrasil/commit/7f29f6c29b4b7ee795441b7b3eb75392d60add74))


### Miscellaneous Chores

* rename sync-&lt;lang&gt; libraries to plugin-&lt;lang&gt; ([#54](https://github.com/mimiskelda/yggdrasil/issues/54)) ([8638236](https://github.com/mimiskelda/yggdrasil/commit/8638236d939f66f8763a52954c70a8458d8cd70f))

## 2.0.0 (2026-12-08)


### ⚠ BREAKING CHANGES

* the plugin modules are released under new tags and asset names. Releases are tagged plugin-<lang>-v<version> (from 2.0.0) instead of sync-<lang>-v<version>, and carry plugin-<lang>.wasm and plugin-<lang>.wasm.sha256 instead of sync-<lang>.wasm and sync-<lang>.wasm.sha256. A workspace that pins a module by URL must change it to https://github.com/mimiskelda/yggdrasil/releases/download/plugin-<lang>-v<version>/plugin-<lang>.wasm and the --from template of sindri pin plugin to .../plugin-<lang>-v{}/plugin-<lang>.wasm. Existing sync-<lang> releases and their assets stay where they are. In this repository the build labels are now //libs/zig/plugin-<lang>:wasm.

### Features

* **plugin-terraform:** offline Terraform / OpenTofu providers from .terraform.lock.hcl through a plugin store ([#59](https://github.com/mimiskelda/yggdrasil/issues/59)) ([7f29f6c](https://github.com/mimiskelda/yggdrasil/commit/7f29f6c29b4b7ee795441b7b3eb75392d60add74))


### Miscellaneous Chores

* rename sync-&lt;lang&gt; libraries to plugin-&lt;lang&gt; ([#54](https://github.com/mimiskelda/yggdrasil/issues/54)) ([8638236](https://github.com/mimiskelda/yggdrasil/commit/8638236d939f66f8763a52954c70a8458d8cd70f))

## 1.0.0 (2026-12-07)


### Features

* **sync-terraform:** derive Terraform / OpenTofu module targets and deps with sindri sync ([#29](https://github.com/mimiskelda/yggdrasil/issues/29)) ([4cedc60](https://github.com/mimiskelda/yggdrasil/commit/4cedc6094d3fd58147709d5817476104e21e59bd))
