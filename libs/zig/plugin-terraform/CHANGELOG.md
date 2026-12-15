# Changelog

## [5.0.0](https://github.com/mimiskelda/yggdrasil/compare/plugin-terraform-v4.0.0...plugin-terraform-v5.0.0) (2026-12-15)


### ⚠ BREAKING CHANGES

* **build-rules:** terraform_fmt_check now also checks the files under a module's tests directory when they are among its inputs, which sync adds for modules with tests: badly formatted test files now fail the check. Run the module's fmt target to fix them. Overlay rules on sr.terraform: fmtCheckSteps gains the tests step.

### Features

* **build-rules:** terraform_test rule, written by plugin-terraform sync ([#200](https://github.com/mimiskelda/yggdrasil/issues/200)) ([fbdd321](https://github.com/mimiskelda/yggdrasil/commit/fbdd321d3f7aff823b93da4715a28b9197bb5b55))
* **sindri-plugin:** share the sync request handler, one error wording in every plugin ([#205](https://github.com/mimiskelda/yggdrasil/issues/205)) ([5bc0f70](https://github.com/mimiskelda/yggdrasil/commit/5bc0f700a1e178604d6e71de041ed5e9a54e50cf))

## [4.0.0](https://github.com/mimiskelda/yggdrasil/compare/plugin-terraform-v3.1.1...plugin-terraform-v4.0.0) (2026-12-10)


### ⚠ BREAKING CHANGES

* **sindri:** delete every `store` child of a WORKSPACE.kdl `plugin` node and let its owning target define the store (go_workspace, cargo_workspace, bun_workspace, terraform_module or plugin_store); request it as role plus label. Rules may no longer name a store in `toolchains`. Plugins must speak sync 3, store 4 and affected 3 (`sdk.store.onlyLockfile` lost its name parameter); re-pin url=/sha256= plugins. A repin of any plugin is now a global --affected change.
* **build-rules:** remove Terraform `store` nodes from WORKSPACE.kdl and `providers` from terraform_validate targets; a workspace with a terraform_module whose srcs hold .terraform.lock.hcl must declare a `plugin "terraform"` node. Validate action keys change. sr.terraform drops Providers, providers, validateToolchains and validateStepsFrom; validateStepsWith takes a Module and cachedCheckWith takes store requests.
* **sindri:** `store "x" lockfile="a" { lockfile "b" }` must be written `store "x" { lockfile "a" "b" }`.
* **plugin-terraform:** the next sync adds a destroy target to every root module, re-creates plan and apply targets deleted by hand, and gives a module that became a root after it was set up all three. Add `skip "terraform_destroy"` (and `skip "terraform_plan" "terraform_apply" in="GLOB"` where wanted) to the terraform plugin's sync block first.
* **sindri:** Sindri speaks only sync protocol 2, so Sindri and every sync plugin (plugin-go, plugin-rust, plugin-terraform, plugin-typescript) must be released and pinned together. `sindri sync` needs a rules source (rules_dir, a rules archive or --rules-dir), and no longer writes a default target whose rule the workspace lacks.
* **build-rules:** zig_fmt_check is a cached action and no longer passes arguments after -- to zig fmt; go_test no longer outputs NAME.log; a go_workspace store or terraform_validate providers name that WORKSPACE.kdl could not declare is rejected by the rule.
* **sindri:** plugins that offer store protocol 2 no longer load.

### Features

* **build-rules:** align go_test, zig_fmt_check and name checks with the other rules ([#151](https://github.com/mimiskelda/yggdrasil/issues/151)) ([15fefb9](https://github.com/mimiskelda/yggdrasil/commit/15fefb936201480ba1543b67424315ba51b1bad0))
* **build-rules:** terraform_module defines its provider store, and validate takes it from the module ([#177](https://github.com/mimiskelda/yggdrasil/issues/177)) ([9916754](https://github.com/mimiskelda/yggdrasil/commit/991675482af52e394903a533a7a05be40d8e0f10))
* **plugin-terraform:** create plan, apply and destroy on every root whenever missing ([#173](https://github.com/mimiskelda/yggdrasil/issues/173)) ([d4f2d2b](https://github.com/mimiskelda/yggdrasil/commit/d4f2d2bff1d8bc360254385fb36ea3b9d21607dd))
* **sindri:** store protocol 3 and a Go module store plugin ([#122](https://github.com/mimiskelda/yggdrasil/issues/122)) ([15bbd64](https://github.com/mimiskelda/yggdrasil/commit/15bbd64f731d00c8ab81e24f456421dbf7b5e4c5))
* **sindri:** sync plugins declare their rules, and the workspace can skip them ([#172](https://github.com/mimiskelda/yggdrasil/issues/172)) ([9767629](https://github.com/mimiskelda/yggdrasil/commit/9767629e2be9fcf26fe86830c28020a17f416852))
* **sindri:** WORKSPACE.kdl declares no stores; drop the store name from the sync, store and affected protocols ([#180](https://github.com/mimiskelda/yggdrasil/issues/180)) ([1128d73](https://github.com/mimiskelda/yggdrasil/commit/1128d73e16f9b5191ee3cbd05ecc2a7293cfc01f))


### Code Refactoring

* **sindri:** a store names every lock file in one lockfile child node ([#174](https://github.com/mimiskelda/yggdrasil/issues/174)) ([3415aba](https://github.com/mimiskelda/yggdrasil/commit/3415aba98bce79adfa9a48edc66a7c503ca53f58))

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
