# Changelog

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
