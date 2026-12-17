# Changelog

## [5.0.1](https://github.com/mimiskelda/yggdrasil/compare/sindri-rule-v5.0.0...sindri-rule-v5.0.1) (2026-12-16)


### Performance Improvements

* **sindri:** skip a cached test's no-op run step ([#214](https://github.com/mimiskelda/yggdrasil/issues/214)) ([5adf69a](https://github.com/mimiskelda/yggdrasil/commit/5adf69a5b74cda3c4731744399b90b6abb4ef2a0))

## [5.0.0](https://github.com/mimiskelda/yggdrasil/compare/sindri-rule-v4.1.0...sindri-rule-v5.0.0) (2026-12-15)


### ⚠ BREAKING CHANGES

* **build-rules:** terraform_fmt_check now also checks the files under a module's tests directory when they are among its inputs, which sync adds for modules with tests: badly formatted test files now fail the check. Run the module's fmt target to fix them. Overlay rules on sr.terraform: fmtCheckSteps gains the tests step.

### Features

* **build-rules:** terraform_test rule, written by plugin-terraform sync ([#200](https://github.com/mimiskelda/yggdrasil/issues/200)) ([fbdd321](https://github.com/mimiskelda/yggdrasil/commit/fbdd321d3f7aff823b93da4715a28b9197bb5b55))

## [4.1.0](https://github.com/mimiskelda/yggdrasil/compare/sindri-rule-v4.0.0...sindri-rule-v4.1.0) (2026-12-14)


### Features

* **build-rules:** cross-compile Zig binaries with zig_compile's target ([#196](https://github.com/mimiskelda/yggdrasil/issues/196)) ([1657f6a](https://github.com/mimiskelda/yggdrasil/commit/1657f6a8ee2075fbcffa7fd590a5a5a73eb0cd4b))

## [4.0.0](https://github.com/mimiskelda/yggdrasil/compare/sindri-rule-v3.0.0...sindri-rule-v4.0.0) (2026-12-14)


### ⚠ BREAKING CHANGES

* **build-rules:** GoToolsInfo, GoThirdPartyInfo and GoPackageInfo carry vet facts; go_workspace, go_library, go_binary, go_test and go_vet must come from the same rules release.

### Features

* **build-rules:** Go vet facts between packages and per-package cross builds ([#194](https://github.com/mimiskelda/yggdrasil/issues/194)) ([c6f7564](https://github.com/mimiskelda/yggdrasil/commit/c6f75646e103aadf1d42df5bb748895bc5ec5463))

## [3.0.0](https://github.com/mimiskelda/yggdrasil/compare/sindri-rule-v2.2.0...sindri-rule-v3.0.0) (2026-12-14)


### ⚠ BREAKING CHANGES

* **build-rules:** Go targets need the new plugin-go and a fresh `./sindri sync` (go_third_party targets and deps). Every Go package a target imports must be a go_library: a generated Go package kept as a filegroup must move to a buf_generate pattern tree `go/*` with sync deriving its go_library. See the build-rules README, "Migrating across a breaking release".

### Features

* **build-rules:** compile each Go package once through the CAS ([#191](https://github.com/mimiskelda/yggdrasil/issues/191)) ([9117b9c](https://github.com/mimiskelda/yggdrasil/commit/9117b9c7efc6640d1f437ba44dd7fc3b63cd8405))

## [2.2.0](https://github.com/mimiskelda/yggdrasil/compare/sindri-rule-v2.1.0...sindri-rule-v2.2.0) (2026-12-14)


### Features

* **build-rules:** route a language per directory with buf_generate pattern trees ([#189](https://github.com/mimiskelda/yggdrasil/issues/189)) ([acc4e7f](https://github.com/mimiskelda/yggdrasil/commit/acc4e7f4c9c5c8b7dfb3f8817e9529599f74e4f9))

## [2.1.0](https://github.com/mimiskelda/yggdrasil/compare/sindri-rule-v2.0.0...sindri-rule-v2.1.0) (2026-12-12)


### Features

* **build-rules:** keep declared plugin output trees in buf_generate ([#188](https://github.com/mimiskelda/yggdrasil/issues/188)) ([6cea928](https://github.com/mimiskelda/yggdrasil/commit/6cea9289530dc0c41f85990386156d172b49415a))

## [2.0.0](https://github.com/mimiskelda/yggdrasil/compare/sindri-rule-v1.0.1...sindri-rule-v2.0.0) (2026-12-10)


### ⚠ BREAKING CHANGES

* **sindri:** replace WORKSPACE.kdl `store "bun_packages"` with a `bun_workspace` target (sync writes it when the root's package.json, bun.lock and bunfig.toml are in the typescript plugin's sync scope), and add `affected "bun.lock" "package.json"` to the typescript plugin to keep the narrowing. Installing Bun targets must reach a bun_workspace through deps. Bun actions' keys change. --output=json drops affected.bun_inputs; an unattributable lock change affects every reader instead of every target. ts_library always returns BunWorkspaceInfo.
* **rules:** replace the root `filegroup "cargo-workspace"` with `cargo_workspace "cargo-workspace"` (or run `sindri sync`, which now writes it) and remove `store "cargo_crates"` from the `plugin "rust"` node of WORKSPACE.kdl (a store named cargo_crates now conflicts with the role). Cargo actions fail at analysis without exactly one direct dep providing CargoWorkspaceInfo, and request the store under `stores`, not `toolchains`, so their keys change. sr.rust.crate_store is removed and sr.rust.toolchains no longer lists cargo_crates. The plugin-rust sync needs the cargo_workspace rule and reads the root Cargo.lock and rustfmt.toml.
* **build-rules:** remove Terraform `store` nodes from WORKSPACE.kdl and `providers` from terraform_validate targets; a workspace with a terraform_module whose srcs hold .terraform.lock.hcl must declare a `plugin "terraform"` node. Validate action keys change. sr.terraform drops Providers, providers, validateToolchains and validateStepsFrom; validateStepsWith takes a Module and cachedCheckWith takes store requests.
* **sindri:** remove `store` from go_workspace targets and the Go `store` nodes from WORKSPACE.kdl (a store named go_modules now conflicts with the go_modules role). GoWorkspaceInfo.store carries a label. Go actions request the store under `stores`, so their keys change. plugin-go sync answers carry no attrs. A rule that sets the store output must declare StoreInfo for --affected to learn it.
* **sindri:** Sindri speaks rule protocol 5 only, so rules pinned for protocol 4 must be updated. Every wasm="//label" plugin is now built before a build, not only the ones that serve a WORKSPACE.kdl store.
* **sindri:** rule error messages for wrong-typed string attributes change.
* **build-rules:** zig_fmt_check is a cached action and no longer passes arguments after -- to zig fmt; go_test no longer outputs NAME.log; a go_workspace store or terraform_validate providers name that WORKSPACE.kdl could not declare is rejected by the rule.
* **sindri:** Sindri speaks affected protocol 2 only; plugins offering affected protocol 1 fall back. The go_deps and go_deps_check rules are removed from the build rules, and plugin-go no longer creates go-deps targets or reads sindri-go-deps.json.

### Features

* **build-rules:** align go_test, zig_fmt_check and name checks with the other rules ([#151](https://github.com/mimiskelda/yggdrasil/issues/151)) ([15fefb9](https://github.com/mimiskelda/yggdrasil/commit/15fefb936201480ba1543b67424315ba51b1bad0))
* **build-rules:** terraform_module defines its provider store, and validate takes it from the module ([#177](https://github.com/mimiskelda/yggdrasil/issues/177)) ([9916754](https://github.com/mimiskelda/yggdrasil/commit/991675482af52e394903a533a7a05be40d8e0f10))
* Go sync, rules and per-package --affected narrowing ([#127](https://github.com/mimiskelda/yggdrasil/issues/127)) ([62e8b90](https://github.com/mimiskelda/yggdrasil/commit/62e8b90f215ded7e4a85722bac90fae23b8d7d97))
* **rules:** Rust moves to target-defined stores with a cargo_workspace rule ([#178](https://github.com/mimiskelda/yggdrasil/issues/178)) ([8e5e685](https://github.com/mimiskelda/yggdrasil/commit/8e5e685c2f3bfe15c136b5dda1d89ba1ee1d934b))
* **sindri:** --affected learns target-defined stores, and Go moves to them ([#176](https://github.com/mimiskelda/yggdrasil/issues/176)) ([78eadae](https://github.com/mimiskelda/yggdrasil/commit/78eadaed89e8ddf4d82a99f1093c8e20d1d2e72d))
* **sindri:** a bun_workspace target defines the Bun package store, and the typescript plugin narrows bun.lock changes ([#179](https://github.com/mimiskelda/yggdrasil/issues/179)) ([3b33a02](https://github.com/mimiskelda/yggdrasil/commit/3b33a02bc7987b49db1ed3b0e120f0c6a94bb9f6))
* **sindri:** affected plugins read their own store; Go narrows from it without a committed map ([#129](https://github.com/mimiskelda/yggdrasil/issues/129)) ([f5927cb](https://github.com/mimiskelda/yggdrasil/commit/f5927cba9c9677dce854962a3aed72844e52b5b6))
* **sindri:** targets define plugin stores, requested by role and label (rule protocol 5) ([#175](https://github.com/mimiskelda/yggdrasil/issues/175)) ([323b901](https://github.com/mimiskelda/yggdrasil/commit/323b9018ad13efdb3ca892b0d79a0f36bad80139))


### Bug Fixes

* **sindri:** read rule declarations with std.zig.Ast and name malformed fields ([#163](https://github.com/mimiskelda/yggdrasil/issues/163)) ([6a70668](https://github.com/mimiskelda/yggdrasil/commit/6a70668d0f66238cbf933e260852f67af9030eab))

## [1.0.1](https://github.com/mimiskelda/yggdrasil/compare/sindri-rule-v1.0.0...sindri-rule-v1.0.1) (2026-12-09)


### Bug Fixes

* **build-rules:** serialize the workspace bun install of concurrent run steps ([#115](https://github.com/mimiskelda/yggdrasil/issues/115)) ([d1e2516](https://github.com/mimiskelda/yggdrasil/commit/d1e25165c650eecd0858557f9ae742c5c7c45c6d))

## 1.0.0 (2026-12-09)


### ⚠ BREAKING CHANGES

* **sindri:** Sindri no longer loads Roc rules or rules archives that contain them (every build-rules release before this one); pin Sindri and build-rules together, port any .roc overlay rule to Zig and drop SINDRI_ROC. The build-rules archive no longer has platform/ or a host object.
* **sindri:** the rule protocol is 4 (protocol 3 plus Zig rules) and Sindri speaks 2 to 4. An older Sindri refuses these rules and names both versions; `sindri pin rules` warns. Workspaces whose rules include a Zig rule need zig on PATH or SINDRI_ZIG.

### Features

* **build-rules:** port npm_package, npm_publish, release_asset and github_release_asset to Zig ([#104](https://github.com/mimiskelda/yggdrasil/issues/104)) ([3c5e32c](https://github.com/mimiskelda/yggdrasil/commit/3c5e32cd95f43c162652535db34e2ca5bd21efe7))
* **build-rules:** port the buf rules to Zig ([#103](https://github.com/mimiskelda/yggdrasil/issues/103)) ([389e187](https://github.com/mimiskelda/yggdrasil/commit/389e18743e2d6c8f3dd832977584077bf00611e9))
* **build-rules:** port the terraform rules from Roc to Zig ([#99](https://github.com/mimiskelda/yggdrasil/issues/99)) ([9a44f7b](https://github.com/mimiskelda/yggdrasil/commit/9a44f7b7b1fbb444585f5804c7f0bf976f37d8da))
* **build-rules:** port the zig rules from Roc to Zig ([#102](https://github.com/mimiskelda/yggdrasil/issues/102)) ([53a0082](https://github.com/mimiskelda/yggdrasil/commit/53a0082de4c57ba966cd7e8ceb142f2e13dcee74))
* **sindri-rule:** add the bun module, a port of platform/Bun.roc ([#96](https://github.com/mimiskelda/yggdrasil/issues/96)) ([83adb87](https://github.com/mimiskelda/yggdrasil/commit/83adb8791e52f79aaf3d4000bf94a7323a09092f))
* **sindri-rule:** add the rust module, a port of the Roc platform's Rust ([#97](https://github.com/mimiskelda/yggdrasil/issues/97)) ([8de499d](https://github.com/mimiskelda/yggdrasil/commit/8de499d5fd63b00b43dc3f2e0c989b152b4a3fe1))
* **sindri:** load build rules written in Zig beside Roc rules ([#94](https://github.com/mimiskelda/yggdrasil/issues/94)) ([1e6583d](https://github.com/mimiskelda/yggdrasil/commit/1e6583d75f52f1960d49eb7003050eee012c76c9))
* **sindri:** remove Roc from Sindri and its build rules ([#112](https://github.com/mimiskelda/yggdrasil/issues/112)) ([5a7c5da](https://github.com/mimiskelda/yggdrasil/commit/5a7c5da3e2359c10abedcaa44c3ab6f09af70768))
* **sindri:** run specs may name locks (rule protocol 4) ([#105](https://github.com/mimiskelda/yggdrasil/issues/105)) ([eaba8a3](https://github.com/mimiskelda/yggdrasil/commit/eaba8a322e2f9bd4e4fb8a4b7186d3c6d9c4397d))
