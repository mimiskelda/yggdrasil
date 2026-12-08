# Changelog

## [5.0.0](https://github.com/mimiskelda/yggdrasil/compare/build-rules-v4.0.0...build-rules-v5.0.0) (2026-12-08)


### ⚠ BREAKING CHANGES

* the plugin modules are released under new tags and asset names. Releases are tagged plugin-<lang>-v<version> (from 2.0.0) instead of sync-<lang>-v<version>, and carry plugin-<lang>.wasm and plugin-<lang>.wasm.sha256 instead of sync-<lang>.wasm and sync-<lang>.wasm.sha256. A workspace that pins a module by URL must change it to https://github.com/mimiskelda/yggdrasil/releases/download/plugin-<lang>-v<version>/plugin-<lang>.wasm and the --from template of sindri pin plugin to .../plugin-<lang>-v{}/plugin-<lang>.wasm. Existing sync-<lang> releases and their assets stay where they are. In this repository the build labels are now //libs/zig/plugin-<lang>:wasm.
* **build-rules:** npm_publish requires the npm policy module to export packageNames and no longer reads release-please-config.json; the script drops --release-config.

### Features

* **build-rules:** build and publish the Sindri rules archive ([#5](https://github.com/mimiskelda/yggdrasil/issues/5)) ([8ebec1a](https://github.com/mimiskelda/yggdrasil/commit/8ebec1a3fb32673f81f4763399c282abc6083463))
* **build-rules:** check npm privacy once per release ([#9](https://github.com/mimiskelda/yggdrasil/issues/9)) ([a6a7d3c](https://github.com/mimiskelda/yggdrasil/commit/a6a7d3cab6a8b386ccf1770bb5e9d296b71546b1))
* **build-rules:** take npm_publish privacy-check names from the policy ([#16](https://github.com/mimiskelda/yggdrasil/issues/16)) ([5939608](https://github.com/mimiskelda/yggdrasil/commit/5939608aaee1ad1864e4a535f1dd949199e06259))
* **build-rules:** Terraform / OpenTofu fmt, validate, plan, apply and destroy rules ([#35](https://github.com/mimiskelda/yggdrasil/issues/35)) ([d200443](https://github.com/mimiskelda/yggdrasil/commit/d200443ee242769282e009b11ded26396aefa24d))
* **plugin-terraform:** offline Terraform / OpenTofu providers from .terraform.lock.hcl through a plugin store ([#59](https://github.com/mimiskelda/yggdrasil/issues/59)) ([7f29f6c](https://github.com/mimiskelda/yggdrasil/commit/7f29f6c29b4b7ee795441b7b3eb75392d60add74))
* **sindri:** bump rules and resolver pins with sindri pin ([#19](https://github.com/mimiskelda/yggdrasil/issues/19)) ([db3652a](https://github.com/mimiskelda/yggdrasil/commit/db3652afe0448742677a2c956542cc75be329a75))
* **sindri:** workspace-local rule overlay over the pinned rules ([#36](https://github.com/mimiskelda/yggdrasil/issues/36)) ([b531d64](https://github.com/mimiskelda/yggdrasil/commit/b531d64d95dc643e4f0b41ff202b18b2645d4754))
* **sync-terraform:** create fmt-check, fmt, validate, plan and apply targets per module ([#39](https://github.com/mimiskelda/yggdrasil/issues/39)) ([2e9c746](https://github.com/mimiskelda/yggdrasil/commit/2e9c746ebfe9d7bc2d40e734a6d78beb8a304549))
* **sync-terraform:** derive Terraform / OpenTofu module targets and deps with sindri sync ([#29](https://github.com/mimiskelda/yggdrasil/issues/29)) ([4cedc60](https://github.com/mimiskelda/yggdrasil/commit/4cedc6094d3fd58147709d5817476104e21e59bd))


### Performance Improvements

* **build-rules:** build Zig's build runner and translate-c tool in Debug in Zig actions ([#47](https://github.com/mimiskelda/yggdrasil/issues/47)) ([a2bcbb1](https://github.com/mimiskelda/yggdrasil/commit/a2bcbb12ad66cf3256bcafe86b9b62e87a891ceb))


### Miscellaneous Chores

* rename sync-&lt;lang&gt; libraries to plugin-&lt;lang&gt; ([#54](https://github.com/mimiskelda/yggdrasil/issues/54)) ([8638236](https://github.com/mimiskelda/yggdrasil/commit/8638236d939f66f8763a52954c70a8458d8cd70f))

## [4.0.0](https://github.com/mimiskelda/yggdrasil/compare/build-rules-v3.1.0...build-rules-v4.0.0) (2026-12-08)


### ⚠ BREAKING CHANGES

* the plugin modules are released under new tags and asset names. Releases are tagged plugin-<lang>-v<version> (from 2.0.0) instead of sync-<lang>-v<version>, and carry plugin-<lang>.wasm and plugin-<lang>.wasm.sha256 instead of sync-<lang>.wasm and sync-<lang>.wasm.sha256. A workspace that pins a module by URL must change it to https://github.com/mimiskelda/yggdrasil/releases/download/plugin-<lang>-v<version>/plugin-<lang>.wasm and the --from template of sindri pin plugin to .../plugin-<lang>-v{}/plugin-<lang>.wasm. Existing sync-<lang> releases and their assets stay where they are. In this repository the build labels are now //libs/zig/plugin-<lang>:wasm.

### Features

* **build-rules:** Terraform / OpenTofu fmt, validate, plan, apply and destroy rules ([#35](https://github.com/mimiskelda/yggdrasil/issues/35)) ([d200443](https://github.com/mimiskelda/yggdrasil/commit/d200443ee242769282e009b11ded26396aefa24d))
* **plugin-terraform:** offline Terraform / OpenTofu providers from .terraform.lock.hcl through a plugin store ([#59](https://github.com/mimiskelda/yggdrasil/issues/59)) ([7f29f6c](https://github.com/mimiskelda/yggdrasil/commit/7f29f6c29b4b7ee795441b7b3eb75392d60add74))
* **sindri:** workspace-local rule overlay over the pinned rules ([#36](https://github.com/mimiskelda/yggdrasil/issues/36)) ([b531d64](https://github.com/mimiskelda/yggdrasil/commit/b531d64d95dc643e4f0b41ff202b18b2645d4754))
* **sync-terraform:** create fmt-check, fmt, validate, plan and apply targets per module ([#39](https://github.com/mimiskelda/yggdrasil/issues/39)) ([2e9c746](https://github.com/mimiskelda/yggdrasil/commit/2e9c746ebfe9d7bc2d40e734a6d78beb8a304549))


### Performance Improvements

* **build-rules:** build Zig's build runner and translate-c tool in Debug in Zig actions ([#47](https://github.com/mimiskelda/yggdrasil/issues/47)) ([a2bcbb1](https://github.com/mimiskelda/yggdrasil/commit/a2bcbb12ad66cf3256bcafe86b9b62e87a891ceb))


### Miscellaneous Chores

* rename sync-&lt;lang&gt; libraries to plugin-&lt;lang&gt; ([#54](https://github.com/mimiskelda/yggdrasil/issues/54)) ([8638236](https://github.com/mimiskelda/yggdrasil/commit/8638236d939f66f8763a52954c70a8458d8cd70f))

## [3.1.0](https://github.com/mimiskelda/yggdrasil/compare/build-rules-v3.0.0...build-rules-v3.1.0) (2026-12-07)


### Features

* **sync-terraform:** derive Terraform / OpenTofu module targets and deps with sindri sync ([#29](https://github.com/mimiskelda/yggdrasil/issues/29)) ([4cedc60](https://github.com/mimiskelda/yggdrasil/commit/4cedc6094d3fd58147709d5817476104e21e59bd))

## [3.0.0](https://github.com/mimiskelda/yggdrasil/compare/build-rules-v2.9.0...build-rules-v3.0.0) (2026-12-07)


### ⚠ BREAKING CHANGES

* **build-rules:** npm_publish requires the npm policy module to export packageNames and no longer reads release-please-config.json; the script drops --release-config.

### Features

* **build-rules:** take npm_publish privacy-check names from the policy ([#16](https://github.com/mimiskelda/yggdrasil/issues/16)) ([5939608](https://github.com/mimiskelda/yggdrasil/commit/5939608aaee1ad1864e4a535f1dd949199e06259))
* **sindri:** bump rules and resolver pins with sindri pin ([#19](https://github.com/mimiskelda/yggdrasil/issues/19)) ([db3652a](https://github.com/mimiskelda/yggdrasil/commit/db3652afe0448742677a2c956542cc75be329a75))

## [2.9.0](https://github.com/mimiskelda/yggdrasil/compare/build-rules-v2.8.0...build-rules-v2.9.0) (2026-12-06)


### Features

* **build-rules:** check npm privacy once per release ([#9](https://github.com/mimiskelda/yggdrasil/issues/9)) ([a6a7d3c](https://github.com/mimiskelda/yggdrasil/commit/a6a7d3cab6a8b386ccf1770bb5e9d296b71546b1))

## [2.8.0](https://github.com/mimiskelda/yggdrasil/compare/build-rules-v2.7.0...build-rules-v2.8.0) (2026-12-05)


### Features

* **build-rules:** build and publish the Sindri rules archive ([#5](https://github.com/mimiskelda/yggdrasil/issues/5)) ([8ebec1a](https://github.com/mimiskelda/yggdrasil/commit/8ebec1a3fb32673f81f4763399c282abc6083463))

## [2.7.0](https://github.com/mimiskelda/hoddmimir/compare/build-rules-v2.6.0...build-rules-v2.7.0) (2026-12-04)


### Features

* **build-rules:** github_release_asset uploads a release asset; select publishes by provider ([#578](https://github.com/mimiskelda/hoddmimir/issues/578)) ([6da3674](https://github.com/mimiskelda/hoddmimir/commit/6da367406e84855ec408f0688751050d302d331e))
* **build-rules:** package_name on Bun run targets builds workspace deps ([#653](https://github.com/mimiskelda/hoddmimir/issues/653)) ([075f081](https://github.com/mimiskelda/hoddmimir/commit/075f081be405aa75ea8cd819b3ad25099368f6a1)), closes [#647](https://github.com/mimiskelda/hoddmimir/issues/647)
* **build-rules:** prebuild crates.io dependencies once per action kind (rust_deps) ([#745](https://github.com/mimiskelda/hoddmimir/issues/745)) ([c2014c4](https://github.com/mimiskelda/hoddmimir/commit/c2014c4434d5b66bf289e387417f3f9eed8dfde6))
* **build-rules:** typed command construction with one renderer (Cmd, Action) ([#654](https://github.com/mimiskelda/hoddmimir/issues/654)) ([bceea07](https://github.com/mimiskelda/hoddmimir/commit/bceea077b39292e4f8964ea368a25aea59162e59)), closes [#633](https://github.com/mimiskelda/hoddmimir/issues/633)
* **sindri:** built-in behaviours CheckInfo, FixInfo, PublishInfo, ServeInfo and split check-mode rules ([#565](https://github.com/mimiskelda/hoddmimir/issues/565)) ([7b1a246](https://github.com/mimiskelda/hoddmimir/commit/7b1a24635c079ffa32aadb47babbc2d5f4c06095))
* **sindri:** retire the manual, ci= and all-packages tags for providers ([#611](https://github.com/mimiskelda/hoddmimir/issues/611)) ([7ca946a](https://github.com/mimiskelda/hoddmimir/commit/7ca946acab10054135504aa0c1aa01bc05c72474))

## [2.6.0](https://github.com/mimiskelda/hoddmimir/compare/build-rules-v2.5.0...build-rules-v2.6.0) (2026-12-02)


### Features

* **build-rules:** cross-compile Rust binaries for Linux and stage them as release assets ([#475](https://github.com/mimiskelda/hoddmimir/issues/475)) ([82e379b](https://github.com/mimiskelda/hoddmimir/commit/82e379b358ff982e245c0fbcfb9f99b82742b5ac))
* **build-rules:** run zig_test as a cached action seeded by a zig_cache archive ([#509](https://github.com/mimiskelda/hoddmimir/issues/509)) ([69b38d8](https://github.com/mimiskelda/hoddmimir/commit/69b38d8fc600c53495b655e5e4c87ea71901d16b))
* **build-rules:** rust_binary, rust_library, rust_test and the Cargo.lock check ([#467](https://github.com/mimiskelda/hoddmimir/issues/467)) ([f62ed73](https://github.com/mimiskelda/hoddmimir/commit/f62ed738c2eb6a23f9f517d992555ea20b3b1a06)), closes [#430](https://github.com/mimiskelda/hoddmimir/issues/430)
* **build-rules:** rust_fmt and rust_clippy ([#468](https://github.com/mimiskelda/hoddmimir/issues/468)) ([e54ba89](https://github.com/mimiskelda/hoddmimir/commit/e54ba890d377bfea5b2127dc53f77f75b0ba6231))
* **build-rules:** rust_static_library, a C-ABI Rust staticlib linked into Zig ([#466](https://github.com/mimiskelda/hoddmimir/issues/466)) ([c368439](https://github.com/mimiskelda/hoddmimir/commit/c368439ab59e29f79d0014a01b8046ea0d4301b6))
* **sindri:** select targets by the providers a rule declares ([#541](https://github.com/mimiskelda/hoddmimir/issues/541)) ([d9e4213](https://github.com/mimiskelda/hoddmimir/commit/d9e42135b1d198831662cec7c2390c2bb33d7edb))
* **sindri:** sindri test runs the selected tests and prints a pass/fail/cached summary ([#512](https://github.com/mimiskelda/hoddmimir/issues/512)) ([fd08e72](https://github.com/mimiskelda/hoddmimir/commit/fd08e721adc7dc65a0b1715e19cd7b3517fbf526)), closes [#505](https://github.com/mimiskelda/hoddmimir/issues/505)
* **sync-rust:** a sindri sync resolver that derives Rust targets from Cargo.toml ([#469](https://github.com/mimiskelda/hoddmimir/issues/469)) ([cbf730e](https://github.com/mimiskelda/hoddmimir/commit/cbf730e7e0ede4163e0d2e33818e523dc61c40d6))


### Bug Fixes

* remove the causes of Sindri-area flakes (buf_breaking base drift, non-atomic sindri-out, sleep during validate, toolchain fetch retry) ([#559](https://github.com/mimiskelda/hoddmimir/issues/559)) ([876c417](https://github.com/mimiskelda/hoddmimir/commit/876c417faa97984ef580e625b7f796200c69560e))


### Performance Improvements

* **build-rules:** link curl's C libraries from a cached zig_install action in Zig tests ([#543](https://github.com/mimiskelda/hoddmimir/issues/543)) ([c7aa6ed](https://github.com/mimiskelda/hoddmimir/commit/c7aa6ed62588f5162d78914f7ea73c5b43ad06f8)), closes [#513](https://github.com/mimiskelda/hoddmimir/issues/513)
* **build-rules:** Rust actions unpack a prebuilt zig cc runtime ([#496](https://github.com/mimiskelda/hoddmimir/issues/496)) ([d9108e5](https://github.com/mimiskelda/hoddmimir/commit/d9108e5fc5182a72c767c872f6b9f2f879c21288)), closes [#484](https://github.com/mimiskelda/hoddmimir/issues/484)
* **sindri:** bind toolchains at a fixed path in the Linux sandbox ([#511](https://github.com/mimiskelda/hoddmimir/issues/511)) ([5f78ca2](https://github.com/mimiskelda/hoddmimir/commit/5f78ca240e1387cc5f64e4bfc7600f68eddbd06f))

## [2.5.0](https://github.com/mimiskelda/hoddmimir/compare/build-rules-v2.4.0...build-rules-v2.5.0) (2026-12-01)


### Features

* **build-rules:** buf_generate writes gen/BUILD.kdl with its package deps ([#415](https://github.com/mimiskelda/hoddmimir/issues/415)) ([0f19a6b](https://github.com/mimiskelda/hoddmimir/commit/0f19a6b53755d76b2fd241e9ea8f99ef451cfafc)), closes [#361](https://github.com/mimiskelda/hoddmimir/issues/361)

## [2.4.0](https://github.com/mimiskelda/hoddmimir/compare/build-rules-v2.3.0...build-rules-v2.4.0) (2026-11-30)


### Features

* **sindri:** keep the srcs of existing targets in line with the resolver in sync ([#367](https://github.com/mimiskelda/hoddmimir/issues/367)) ([59ad0aa](https://github.com/mimiskelda/hoddmimir/commit/59ad0aad44ae397e99cc27674da976b42937774b))

## [2.3.0](https://github.com/mimiskelda/hoddmimir/compare/build-rules-v2.2.0...build-rules-v2.3.0) (2026-11-29)


### Features

* **build-rules:** add buf_generate, buf_lint and buf_breaking rules ([#289](https://github.com/mimiskelda/hoddmimir/issues/289)) ([8666692](https://github.com/mimiskelda/hoddmimir/commit/86666925bdb7b078d898ac7eac029683b59a7404))
* **sindri:** install Bun dependencies offline from a store fetched from bun.lock ([#225](https://github.com/mimiskelda/hoddmimir/issues/225)) ([afc46d4](https://github.com/mimiskelda/hoddmimir/commit/afc46d4a7971f74052e57802f35783d6f1b9aeb4)), closes [#110](https://github.com/mimiskelda/hoddmimir/issues/110)
* **sindri:** kill an action at its timeout with its process group and name the target ([#283](https://github.com/mimiskelda/hoddmimir/issues/283)) ([ee448ea](https://github.com/mimiskelda/hoddmimir/commit/ee448ea18351618bb75d17364c7e688abfe268f7))
* **stacks:** add the stacks/ conventions, the Pulumi secrets key and an example stack ([#227](https://github.com/mimiskelda/hoddmimir/issues/227)) ([21dc607](https://github.com/mimiskelda/hoddmimir/commit/21dc6070ab75b4cf86739fb8dfde33b373e7b706))

## [2.2.0](https://github.com/mimiskelda/hoddmimir/compare/build-rules-v2.1.0...build-rules-v2.2.0) (2026-11-29)


### Features

* **build-rules:** run npm_package as validated, cached actions ([#153](https://github.com/mimiskelda/hoddmimir/issues/153)) ([71de5ef](https://github.com/mimiskelda/hoddmimir/commit/71de5efe9e120fa0f5bd1f0c0455ec9929dac0a1))

## [2.1.0](https://github.com/mimiskelda/hoddmimir/compare/build-rules-v2.0.0...build-rules-v2.1.0) (2026-11-29)


### Features

* **build-rules:** run bun_* rules as cached, hermetic actions ([#117](https://github.com/mimiskelda/hoddmimir/issues/117)) ([fdc5d38](https://github.com/mimiskelda/hoddmimir/commit/fdc5d380559322f3ceffc697182f8c931d4d2566))

## [2.0.0](https://github.com/mimiskelda/hoddmimir/compare/build-rules-v1.0.0...build-rules-v2.0.0) (2026-11-28)


### ⚠ BREAKING CHANGES

* **build-rules:** rules must be written in the Roc 0.1 language, the platform's JSON module is JsonValue, and a rule reads the target's package as input.pkg.
* Node and pnpm are no longer provisioned or used, and //:workflow-node is renamed //:workflow-script (it runs bun). The oxlint, scriptc_binary, ts_check, ts_test and workflow_node rules are removed. The published packages ship a bundled dist/index.js.

### Features

* build native release assets with Sindri rules ([#30](https://github.com/mimiskelda/hoddmimir/issues/30)) ([0153d4c](https://github.com/mimiskelda/hoddmimir/commit/0153d4c68ffbccc651d770209e9b87bf0d4bd086))
* **build-rules:** add zig_fmt, roc_format and roc_check rules ([80b3f92](https://github.com/mimiskelda/hoddmimir/commit/80b3f9252a697e91642c73cbbda4e4b572166596))
* **build-rules:** run rules on a Roc Wasm platform with parity to the Zig rules ([9a318b7](https://github.com/mimiskelda/hoddmimir/commit/9a318b7002c9d0d8a54a22938561ce1184e9454d))
* **sindri:** pinned hermetic toolchains ([#67](https://github.com/mimiskelda/hoddmimir/issues/67)) ([177fd11](https://github.com/mimiskelda/hoddmimir/commit/177fd1136bca77acbe462bef6b23124e13a0927a))
* use prebuilt Sindri binaries in the launcher, compiling otherwise ([#61](https://github.com/mimiskelda/hoddmimir/issues/61)) ([1dd076a](https://github.com/mimiskelda/hoddmimir/commit/1dd076a292f5fc5eda0c2eb926b32cfb2011c319))


### Bug Fixes

* **build-rules:** work around miscompiled small-string equality in Roc ([#32](https://github.com/mimiskelda/hoddmimir/issues/32)) ([903d5b4](https://github.com/mimiskelda/hoddmimir/commit/903d5b4e944d9c28870deff72f99e62b98eff1de))
* **sindri:** extract zip, tar.gz, tar.xz and tar.zst archives natively ([74cdee4](https://github.com/mimiskelda/hoddmimir/commit/74cdee477685ed879b05fbd20be59cdf137b4ea2))


### Code Refactoring

* **build-rules:** port the Roc rules to the Roc 0.1.0-RC2 compiler ([#57](https://github.com/mimiskelda/hoddmimir/issues/57)) ([ec5ea7f](https://github.com/mimiskelda/hoddmimir/commit/ec5ea7f723a7358fb63046a06122d21fbc718c03))


### Build System

* make Bun canary the only JavaScript/TypeScript tool ([d96b586](https://github.com/mimiskelda/hoddmimir/commit/d96b586f7c5befa8eb14ed23f581b105840a3297))

## 1.0.0 (2026-11-26)


### Features

* **sindri:** add Action IR, Wasmtime Roc host, rule caching, and sample Roc rules ([01a4507](https://github.com/mimiskelda/hoddmimir/commit/01a450762e19dc3664b9d846af5516c651b4775e))
* **sindri:** replace Pants with Sindri on-the-fly launcher and rules ([55415e9](https://github.com/mimiskelda/hoddmimir/commit/55415e9546684242aec295c95413dec64debdbd7))


### Bug Fixes

* **ci:** repair setup-sindri wasmtime extraction, scriptc native build, and npm publish filtering ([704d929](https://github.com/mimiskelda/hoddmimir/commit/704d9294cf235f408b68af540aaf372d2a6c1931))
