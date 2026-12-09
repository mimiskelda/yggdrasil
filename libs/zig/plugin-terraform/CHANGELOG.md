# Changelog

## [3.1.1](https://github.com/mimiskelda/yggdrasil/compare/plugin-terraform-v3.1.0...plugin-terraform-v3.1.1) (2026-12-09)


### Bug Fixes

* **build-rules:** drop the archive builder's Roc check and protocol history ([#119](https://github.com/mimiskelda/yggdrasil/issues/119)) ([b78f642](https://github.com/mimiskelda/yggdrasil/commit/b78f642a25a18ea340dbe81da6205f045cba1d7f))

## [3.1.0](https://github.com/mimiskelda/yggdrasil/compare/plugin-terraform-v3.0.0...plugin-terraform-v3.1.0) (2026-12-09)


### Features

* **ci:** Debug Sindri for branch checks; fixture tests share the outer store ([#106](https://github.com/mimiskelda/yggdrasil/issues/106)) ([1762098](https://github.com/mimiskelda/yggdrasil/commit/17620983a23e917ee59242bff854e70b796066f3))
* **sindri:** run run steps in the scheduler, beside the actions ([#108](https://github.com/mimiskelda/yggdrasil/issues/108)) ([1b9bde8](https://github.com/mimiskelda/yggdrasil/commit/1b9bde8603cb0809da5ee48a585118f12b0b9e44))

## [3.0.0](https://github.com/mimiskelda/yggdrasil/compare/plugin-terraform-v2.1.0...plugin-terraform-v3.0.0) (2026-12-08)


### ⚠ BREAKING CHANGES

* **sindri:** plugins offering store protocol 1 no longer work with this Sindri; they must answer "protocol": 2 and advertise "store": 2.

### Features

* **sindri:** bun_packages becomes a store of the typescript plugin ([#89](https://github.com/mimiskelda/yggdrasil/issues/89)) ([6ed79c7](https://github.com/mimiskelda/yggdrasil/commit/6ed79c7f3279532487d317b04e2dd68575ef6dba))

## [2.1.0](https://github.com/mimiskelda/yggdrasil/compare/plugin-terraform-v2.0.0...plugin-terraform-v2.1.0) (2026-12-08)


### Features

* **terraform:** validate modules that call remote sources from a vendored tree ([#75](https://github.com/mimiskelda/yggdrasil/issues/75)) ([cdd4683](https://github.com/mimiskelda/yggdrasil/commit/cdd4683e9a7695d1c4e3e5c04ef99e1d0978e6b3))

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
