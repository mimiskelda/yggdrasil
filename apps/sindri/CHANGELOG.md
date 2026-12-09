# Changelog

## [6.0.0](https://github.com/mimiskelda/yggdrasil/compare/sindri-v5.0.0...sindri-v6.0.0) (2026-12-09)


### ⚠ BREAKING CHANGES

* **sindri:** a plugin module that does not export `sindri_plugin` fails to load (every released plugin exports it: typescript 3.0.0, rust 3.1.0, terraform 3.1.0). Roc rules trees fail as declaring no rule protocol. The old `sync { resolver }`, `bun_packages` and `cargo_crates` WORKSPACE.kdl nodes get no migration message (the parser ignores unknown top-level nodes), and the tags `manual`, `all-packages` and `ci` fail as any undeclared tag.

### Features

* **sindri:** speak only the current rule and plugin protocols ([#117](https://github.com/mimiskelda/yggdrasil/issues/117)) ([2561e0e](https://github.com/mimiskelda/yggdrasil/commit/2561e0e47394e3fc82f4afedb252538201dfc6c8))

## [5.0.0](https://github.com/mimiskelda/yggdrasil/compare/sindri-v4.0.0...sindri-v5.0.0) (2026-12-09)


### ⚠ BREAKING CHANGES

* **sindri:** Sindri no longer loads Roc rules or rules archives that contain them (every build-rules release before this one); pin Sindri and build-rules together, port any .roc overlay rule to Zig and drop SINDRI_ROC. The build-rules archive no longer has platform/ or a host object.
* **sindri:** the rule protocol is 4 (protocol 3 plus Zig rules) and Sindri speaks 2 to 4. An older Sindri refuses these rules and names both versions; `sindri pin rules` warns. Workspaces whose rules include a Zig rule need zig on PATH or SINDRI_ZIG.

### Features

* **build-rules:** port the zig rules from Roc to Zig ([#102](https://github.com/mimiskelda/yggdrasil/issues/102)) ([53a0082](https://github.com/mimiskelda/yggdrasil/commit/53a0082de4c57ba966cd7e8ceb142f2e13dcee74))
* **ci:** Debug Sindri for branch checks; fixture tests share the outer store ([#106](https://github.com/mimiskelda/yggdrasil/issues/106)) ([1762098](https://github.com/mimiskelda/yggdrasil/commit/17620983a23e917ee59242bff854e70b796066f3))
* **sindri:** load build rules written in Zig beside Roc rules ([#94](https://github.com/mimiskelda/yggdrasil/issues/94)) ([1e6583d](https://github.com/mimiskelda/yggdrasil/commit/1e6583d75f52f1960d49eb7003050eee012c76c9))
* **sindri:** remove Roc from Sindri and its build rules ([#112](https://github.com/mimiskelda/yggdrasil/issues/112)) ([5a7c5da](https://github.com/mimiskelda/yggdrasil/commit/5a7c5da3e2359c10abedcaa44c3ab6f09af70768))
* **sindri:** run run steps in the scheduler, beside the actions ([#108](https://github.com/mimiskelda/yggdrasil/issues/108)) ([1b9bde8](https://github.com/mimiskelda/yggdrasil/commit/1b9bde8603cb0809da5ee48a585118f12b0b9e44))
* **sindri:** run specs may name locks (rule protocol 4) ([#105](https://github.com/mimiskelda/yggdrasil/issues/105)) ([eaba8a3](https://github.com/mimiskelda/yggdrasil/commit/eaba8a322e2f9bd4e4fb8a4b7186d3c6d9c4397d))

## [4.0.0](https://github.com/mimiskelda/yggdrasil/compare/sindri-v3.1.0...sindri-v4.0.0) (2026-12-08)


### ⚠ BREAKING CHANGES

* **sindri:** the module now exports sindri_plugin and offers store protocol 2, which a Sindri without plugin store protocol 2 refuses.
* **sindri:** plugins offering store protocol 1 no longer work with this Sindri; they must answer "protocol": 2 and advertise "store": 2.

### Features

* **ci:** annotate Sindri failures from the build event stream ([#87](https://github.com/mimiskelda/yggdrasil/issues/87)) ([b2167fb](https://github.com/mimiskelda/yggdrasil/commit/b2167fbb52c0ef1bdceaa0ab21e0f2874cbb046d))
* **sindri:** bun_packages becomes a store of the typescript plugin ([#89](https://github.com/mimiskelda/yggdrasil/issues/89)) ([6ed79c7](https://github.com/mimiskelda/yggdrasil/commit/6ed79c7f3279532487d317b04e2dd68575ef6dba))
* **sindri:** cargo_crates becomes a store of the rust plugin ([#92](https://github.com/mimiskelda/yggdrasil/issues/92)) ([31d8be4](https://github.com/mimiskelda/yggdrasil/commit/31d8be48b5e78222c8d001f3af11ad73b7e1fa5b))
* **sindri:** let a plugin store use a wasm=//label plugin ([#85](https://github.com/mimiskelda/yggdrasil/issues/85)) ([216d0d2](https://github.com/mimiskelda/yggdrasil/commit/216d0d27f62b677d74ef689bfc7f450c3b437c9b))
* **sindri:** save the output of failed run and check steps for build events ([#91](https://github.com/mimiskelda/yggdrasil/issues/91)) ([c1ff153](https://github.com/mimiskelda/yggdrasil/commit/c1ff153c387c124eb70265fa61da3c5326c570e4))


### Bug Fixes

* **sindri:** align query visibility, affected notes and the build empty-selection stream ([#93](https://github.com/mimiskelda/yggdrasil/issues/93)) ([b18478f](https://github.com/mimiskelda/yggdrasil/commit/b18478f929287b856541cd1a5033ce66570f4a20))

## [3.1.0](https://github.com/mimiskelda/yggdrasil/compare/sindri-v3.0.0...sindri-v3.1.0) (2026-12-08)


### Features

* **sindri:** profile and trace sync's own phases; keep CI checks traces ([#72](https://github.com/mimiskelda/yggdrasil/issues/72)) ([6915f09](https://github.com/mimiskelda/yggdrasil/commit/6915f097cbbd8a9e33755266f9df69e7605e6c00))
* **sindri:** run the check run steps of one invocation concurrently ([#74](https://github.com/mimiskelda/yggdrasil/issues/74)) ([c044cd0](https://github.com/mimiskelda/yggdrasil/commit/c044cd089fe3bda2669d597b61a01029f1c39479))
* **sindri:** write a build event stream with --build-event-file ([#77](https://github.com/mimiskelda/yggdrasil/issues/77)) ([afa05cc](https://github.com/mimiskelda/yggdrasil/commit/afa05ccc7e4589007ca2bf13ff4ce9b8fa7e6cbe))

## [3.0.0](https://github.com/mimiskelda/yggdrasil/compare/sindri-v2.11.1...sindri-v3.0.0) (2026-12-08)


### ⚠ BREAKING CHANGES

* the plugin modules are released under new tags and asset names. Releases are tagged plugin-<lang>-v<version> (from 2.0.0) instead of sync-<lang>-v<version>, and carry plugin-<lang>.wasm and plugin-<lang>.wasm.sha256 instead of sync-<lang>.wasm and sync-<lang>.wasm.sha256. A workspace that pins a module by URL must change it to https://github.com/mimiskelda/yggdrasil/releases/download/plugin-<lang>-v<version>/plugin-<lang>.wasm and the --from template of sindri pin plugin to .../plugin-<lang>-v{}/plugin-<lang>.wasm. Existing sync-<lang> releases and their assets stay where they are. In this repository the build labels are now //libs/zig/plugin-<lang>:wasm.
* **sindri:** the top-level `sync { resolver ... }` block is refused. Write each resolver as `plugin "<name>" <wasm= or url= sha256=> { sync { include ...; exclude ... } }`. `sindri pin resolver <name> <source>` is removed: use `sindri pin plugin <name> <source>`.

### Features

* **plugin-terraform:** offline Terraform / OpenTofu providers from .terraform.lock.hcl through a plugin store ([#59](https://github.com/mimiskelda/yggdrasil/issues/59)) ([7f29f6c](https://github.com/mimiskelda/yggdrasil/commit/7f29f6c29b4b7ee795441b7b3eb75392d60add74))
* **sindri:** one plugin system: plugin nodes with a sync and a store capability ([#48](https://github.com/mimiskelda/yggdrasil/issues/48)) ([1bd3e3a](https://github.com/mimiskelda/yggdrasil/commit/1bd3e3a3ceeafb51aacfa03212e8e90290b97c59))
* **sindri:** SINDRI_REQUIRE_SANDBOX fails instead of falling back, and CI runs actions under bwrap ([#40](https://github.com/mimiskelda/yggdrasil/issues/40)) ([093a33d](https://github.com/mimiskelda/yggdrasil/commit/093a33d00be403b6f8bc11f0cc59451d4d81133d))
* **sindri:** workspace-local rule overlay over the pinned rules ([#36](https://github.com/mimiskelda/yggdrasil/issues/36)) ([b531d64](https://github.com/mimiskelda/yggdrasil/commit/b531d64d95dc643e4f0b41ff202b18b2645d4754))


### Bug Fixes

* **sindri:** fail with a clear message when wasmtime.h is missing ([#53](https://github.com/mimiskelda/yggdrasil/issues/53)) ([636056f](https://github.com/mimiskelda/yggdrasil/commit/636056f3c9931f05bd815dcb6872c8b54c7fb6f9))
* **sindri:** fall back with the reason when bwrap cannot sandbox, and test the bwrap path ([#31](https://github.com/mimiskelda/yggdrasil/issues/31)) ([e4c95a2](https://github.com/mimiskelda/yggdrasil/commit/e4c95a27840caa6a872e400a90959515d1aa0fe4))
* **sindri:** give each label its own failure log file ([#49](https://github.com/mimiskelda/yggdrasil/issues/49)) ([9af08d8](https://github.com/mimiskelda/yggdrasil/commit/9af08d8e1300416c48e2ef6badf0cef0aa604cd1))
* **sindri:** match anchored gitignore rules at any depth ([#57](https://github.com/mimiskelda/yggdrasil/issues/57)) ([4ece55e](https://github.com/mimiskelda/yggdrasil/commit/4ece55ed89a827f6e9eaeb139a06992e63309b53))
* **sindri:** read declared outputs through the descriptor that passed the sandbox check ([#24](https://github.com/mimiskelda/yggdrasil/issues/24)) ([e3e8348](https://github.com/mimiskelda/yggdrasil/commit/e3e8348acfb89d51e9bf3f30ce01ba8e473ac7be))


### Performance Improvements

* **sindri:** bound memory of sindri test run-step output and the --ci failure report ([#32](https://github.com/mimiskelda/yggdrasil/issues/32)) ([3162551](https://github.com/mimiskelda/yggdrasil/commit/31625512d16466ac467207c54c400ae65b69b6a7))
* **sindri:** build one CSR scheduler graph and pop a cursor ready queue ([#60](https://github.com/mimiskelda/yggdrasil/issues/60)) ([47cda6c](https://github.com/mimiskelda/yggdrasil/commit/47cda6cc882f0bf39e9d93fc42105ca08838374c))
* **sindri:** collapse SourceCache map lookups in ingest and serialize ([#52](https://github.com/mimiskelda/yggdrasil/issues/52)) ([a4c0444](https://github.com/mimiskelda/yggdrasil/commit/a4c04445ed4277a4549973701e12bb09a1e48c60))
* **sindri:** find affected targets and lockfile workspaces in linear time ([#61](https://github.com/mimiskelda/yggdrasil/issues/61)) ([ea29f41](https://github.com/mimiskelda/yggdrasil/commit/ea29f4176f94f83a98cb417b18fefe30c24b9198))
* **sindri:** hash a blob once where its digest is already known ([#56](https://github.com/mimiskelda/yggdrasil/issues/56)) ([d927c9e](https://github.com/mimiskelda/yggdrasil/commit/d927c9e01dc7265d789167aaf98ecda07a348e3f))
* **sindri:** memoize REAPI Directory conversion of shared subtrees in RemoteExecutor ([#65](https://github.com/mimiskelda/yggdrasil/issues/65)) ([6770e7b](https://github.com/mimiskelda/yggdrasil/commit/6770e7bff024b69ac5fdaf7f86fcaac80d4d2370))
* **sindri:** release throwaway arenas early and reuse the affected graph in query ([#63](https://github.com/mimiskelda/yggdrasil/issues/63)) ([5aca1ce](https://github.com/mimiskelda/yggdrasil/commit/5aca1ce18d5ac294fc73f7891e412e1bd8674fef))
* **sindri:** reuse the last parent directory in archive extraction ([#44](https://github.com/mimiskelda/yggdrasil/issues/44)) ([14a8e21](https://github.com/mimiskelda/yggdrasil/commit/14a8e21b5d54054f6d70a397a443a080c43e8bce))
* **sindri:** take Merkle building, output writes and toolchain installs out from under global locks ([#43](https://github.com/mimiskelda/yggdrasil/issues/43)) ([8f80804](https://github.com/mimiskelda/yggdrasil/commit/8f808046b360d3cadcc9f0ea1addd2eb9ae10f36))
* **sindri:** track visited depsets and artifacts in bitsets in DepsetStore.flatten ([#55](https://github.com/mimiskelda/yggdrasil/issues/55)) ([5c41ad7](https://github.com/mimiskelda/yggdrasil/commit/5c41ad7476f480d8224416715722cbc37570a5c2))


### Miscellaneous Chores

* rename sync-&lt;lang&gt; libraries to plugin-&lt;lang&gt; ([#54](https://github.com/mimiskelda/yggdrasil/issues/54)) ([8638236](https://github.com/mimiskelda/yggdrasil/commit/8638236d939f66f8763a52954c70a8458d8cd70f))

## [2.11.1](https://github.com/mimiskelda/yggdrasil/compare/sindri-v2.11.0...sindri-v2.11.1) (2026-12-07)


### Bug Fixes

* **sindri:** check Wasmtime result kinds and guard zero-length C slices ([#26](https://github.com/mimiskelda/yggdrasil/issues/26)) ([75433be](https://github.com/mimiskelda/yggdrasil/commit/75433bedadc5fbb92f62071d7faf3606f6e5730b))
* **sindri:** close lockfile, select, BUILD file, gitignore, glob and CLI parser edge cases ([#28](https://github.com/mimiskelda/yggdrasil/issues/28)) ([f160c2f](https://github.com/mimiskelda/yggdrasil/commit/f160c2f1f468acfa91a3b8fe63674350687e5350))
* **sindri:** keep warnings out of a replayed action-output stream ([#25](https://github.com/mimiskelda/yggdrasil/issues/25)) ([c6a70aa](https://github.com/mimiskelda/yggdrasil/commit/c6a70aa6bb44aeefb2c5fd8fb4ec7e28be7fc5e8))
* **sindri:** log silent timed-out tests and return main's exit code ([#23](https://github.com/mimiskelda/yggdrasil/issues/23)) ([40cc3cc](https://github.com/mimiskelda/yggdrasil/commit/40cc3ccf877785283b67b26d563ddea316e12510))
* **sindri:** owner() names every owning target and a query exclusion needs a left-hand side ([#30](https://github.com/mimiskelda/yggdrasil/issues/30)) ([36c597f](https://github.com/mimiskelda/yggdrasil/commit/36c597f2959634fb37550767eb7b9f4066e1dcae))
* **sindri:** stop sync panicking when it adds a glob to a srcs block it empties ([#21](https://github.com/mimiskelda/yggdrasil/issues/21)) ([34ab21e](https://github.com/mimiskelda/yggdrasil/commit/34ab21ee258186d7a79c25b61be2094526944fe5))
* **sindri:** stop test HTTP servers writing to std's shared Reader.ending ([#33](https://github.com/mimiskelda/yggdrasil/issues/33)) ([141aa8b](https://github.com/mimiskelda/yggdrasil/commit/141aa8bb90bb9ceb82497cc6d1fb19baabfebe46))

## [2.11.0](https://github.com/mimiskelda/yggdrasil/compare/sindri-v2.10.0...sindri-v2.11.0) (2026-12-07)


### Features

* **sindri:** bump rules and resolver pins with sindri pin ([#19](https://github.com/mimiskelda/yggdrasil/issues/19)) ([db3652a](https://github.com/mimiskelda/yggdrasil/commit/db3652afe0448742677a2c956542cc75be329a75))


### Bug Fixes

* **sindri:** name the target, dep and allowed patterns in a visibility violation ([#17](https://github.com/mimiskelda/yggdrasil/issues/17)) ([8768f4a](https://github.com/mimiskelda/yggdrasil/commit/8768f4a2e44eadeaba1bf9098db5d790bfecb6a2))


### Performance Improvements

* **sindri:** narrow --affected's rules_dir global input to evaluation inputs ([#20](https://github.com/mimiskelda/yggdrasil/issues/20)) ([ec54336](https://github.com/mimiskelda/yggdrasil/commit/ec54336cdcdd96edf52f713e0b613b364833d621))

## [2.10.0](https://github.com/mimiskelda/yggdrasil/compare/sindri-v2.9.0...sindri-v2.10.0) (2026-12-06)


### Features

* **sindri:** pin sync resolver modules by url and sha256 and publish them with their releases ([#11](https://github.com/mimiskelda/yggdrasil/issues/11)) ([16d5ba3](https://github.com/mimiskelda/yggdrasil/commit/16d5ba377db47024044f2594685e765fdef2bc5b))

## [2.9.0](https://github.com/mimiskelda/yggdrasil/compare/sindri-v2.8.0...sindri-v2.9.0) (2026-12-05)


### Features

* **build-rules:** build and publish the Sindri rules archive ([#5](https://github.com/mimiskelda/yggdrasil/issues/5)) ([8ebec1a](https://github.com/mimiskelda/yggdrasil/commit/8ebec1a3fb32673f81f4763399c282abc6083463))

## [2.8.0](https://github.com/mimiskelda/hoddmimir/compare/sindri-v2.7.0...sindri-v2.8.0) (2026-12-04)


### Features

* **build-rules:** github_release_asset uploads a release asset; select publishes by provider ([#578](https://github.com/mimiskelda/hoddmimir/issues/578)) ([6da3674](https://github.com/mimiskelda/hoddmimir/commit/6da367406e84855ec408f0688751050d302d331e))
* **heimdall:** seed the root, Regent and Sindri views ([#589](https://github.com/mimiskelda/hoddmimir/issues/589)) ([307e9ba](https://github.com/mimiskelda/hoddmimir/commit/307e9baf842c1dc21caccd8c021a5775a4d1c03d))
* **sindri:** built-in behaviours CheckInfo, FixInfo, PublishInfo, ServeInfo and split check-mode rules ([#565](https://github.com/mimiskelda/hoddmimir/issues/565)) ([7b1a246](https://github.com/mimiskelda/hoddmimir/commit/7b1a24635c079ffa32aadb47babbc2d5f4c06095))
* **sindri:** retire the manual, ci= and all-packages tags for providers ([#611](https://github.com/mimiskelda/hoddmimir/issues/611)) ([7ca946a](https://github.com/mimiskelda/hoddmimir/commit/7ca946acab10054135504aa0c1aa01bc05c72474))


### Bug Fixes

* **sindri:** --affected matches a deleted file against srcs globs as written ([#642](https://github.com/mimiskelda/hoddmimir/issues/642)) ([acc4e60](https://github.com/mimiskelda/hoddmimir/commit/acc4e6086517380e710efb470b09df0bd01c625b))
* **sindri:** copy failed test attempts into the test summary's arena ([#705](https://github.com/mimiskelda/hoddmimir/issues/705)) ([4dadbb8](https://github.com/mimiskelda/hoddmimir/commit/4dadbb853e43366b2244aa5241cc10398973a043)), closes [#659](https://github.com/mimiskelda/hoddmimir/issues/659)
* **sindri:** fail stalled fetches instead of hanging forever ([#641](https://github.com/mimiskelda/hoddmimir/issues/641)) ([f5c4d35](https://github.com/mimiskelda/hoddmimir/commit/f5c4d3500f25fea2f8c268726bae6205d91783ca)), closes [#606](https://github.com/mimiskelda/hoddmimir/issues/606)
* **sindri:** fit batch requests to the server's message limit and map remote statuses ([#762](https://github.com/mimiskelda/hoddmimir/issues/762)) ([f883dca](https://github.com/mimiskelda/hoddmimir/commit/f883dcaf1df96576e492404722efa5580df276dc))
* **sindri:** forward producing actions through targets without actions ([#711](https://github.com/mimiskelda/hoddmimir/issues/711)) ([28562c9](https://github.com/mimiskelda/hoddmimir/commit/28562c943cd9eff32ace4a20493e0f582c553847))
* **sindri:** free error-path allocations once and keep sync's cleanup in bounds ([#764](https://github.com/mimiskelda/hoddmimir/issues/764)) ([f41ea07](https://github.com/mimiskelda/hoddmimir/commit/f41ea074a32d69cbc5b7f6dab82865882f68e178))
* **sindri:** gate launcher-startup wall time only when the launcher differs ([#583](https://github.com/mimiskelda/hoddmimir/issues/583)) ([e50e6b6](https://github.com/mimiskelda/hoddmimir/commit/e50e6b6f81a8f23cc64f23cb8c81976a7ddd627e))
* **sindri:** give remote actions absolute toolchain paths through an engine launcher ([#773](https://github.com/mimiskelda/hoddmimir/issues/773)) ([0b6cac3](https://github.com/mimiskelda/hoddmimir/commit/0b6cac3890d690dd405d9d25f63511f397136aa4))
* **sindri:** keep outputs, PATH and WORKSPACE.kdl paths inside their bounds ([#704](https://github.com/mimiskelda/hoddmimir/issues/704)) ([ab9c1a6](https://github.com/mimiskelda/hoddmimir/commit/ab9c1a695011234a456eb73e156473158dcdf615))
* **sindri:** pair base and head run by run in the benchmark gate ([#701](https://github.com/mimiskelda/hoddmimir/issues/701)) ([42dee82](https://github.com/mimiskelda/hoddmimir/commit/42dee827447e7a7295afd85f597c955e878e26dc))
* **sindri:** re-upload inputs evicted before Execute, and upload each blob once across concurrent remote actions ([#765](https://github.com/mimiskelda/hoddmimir/issues/765)) ([eb7bdde](https://github.com/mimiskelda/hoddmimir/commit/eb7bdde298e90e5c43c969384d8464ca5eded9d0)), closes [#752](https://github.com/mimiskelda/hoddmimir/issues/752)
* **sindri:** rename toolchain and store trees into place before sealing them read-only ([#831](https://github.com/mimiskelda/hoddmimir/issues/831)) ([fb2441b](https://github.com/mimiskelda/hoddmimir/commit/fb2441beb1e63905948c0779a829ab057ad498fd))
* **sindri:** serialise shared stderr, signal only unreaped children, keep the scheduler from panicking ([#715](https://github.com/mimiskelda/hoddmimir/issues/715)) ([773c053](https://github.com/mimiskelda/hoddmimir/commit/773c053d33b8680851f0e5944b917d7c4bbf89f5))
* **sindri:** source cache staleness and archive/package store extraction races ([#760](https://github.com/mimiskelda/hoddmimir/issues/760)) ([4ebff5b](https://github.com/mimiskelda/hoddmimir/commit/4ebff5b4029206f232a51fe1e5f7f64efb4ae0f6))


### Performance Improvements

* **sindri:** compile a run's missing rules concurrently before analysis ([#746](https://github.com/mimiskelda/hoddmimir/issues/746)) ([6a8e870](https://github.com/mimiskelda/hoddmimir/commit/6a8e870e82aa169bdcd5848e5e111a035025a09b))
* **sindri:** fetch a run's compiled rules from the remote cache concurrently ([#740](https://github.com/mimiskelda/hoddmimir/issues/740)) ([cb116d0](https://github.com/mimiskelda/hoddmimir/commit/cb116d0cb0447eb0a2cf3c98a2ca3949ccce4986))
* **sindri:** hash only compile inputs into the rules context digest ([#799](https://github.com/mimiskelda/hoddmimir/issues/799)) ([dada5ab](https://github.com/mimiskelda/hoddmimir/commit/dada5abe9e0fdd3b4034dda759c8c83b12fe4444)), closes [#794](https://github.com/mimiskelda/hoddmimir/issues/794)
* **sindri:** look a remote-execution miss up once instead of twice ([#737](https://github.com/mimiskelda/hoddmimir/issues/737)) ([4f2abd0](https://github.com/mimiskelda/hoddmimir/commit/4f2abd0839c8f13fb193e015cac79bae80ad6544)), closes [#679](https://github.com/mimiskelda/hoddmimir/issues/679)
* **sindri:** reuse libcurl easy handles so requests keep their connections ([#731](https://github.com/mimiskelda/hoddmimir/issues/731)) ([6557d23](https://github.com/mimiskelda/hoddmimir/commit/6557d23638a48433f2fb956f2efd75be44c6e3ed))
* **sindri:** share compiled rule Wasm through the remote cache ([#736](https://github.com/mimiskelda/hoddmimir/issues/736)) ([cfef919](https://github.com/mimiskelda/hoddmimir/commit/cfef919b9a800c05dcdb01c21affeda361da455a))
* **sindri:** spool captured action streams to disk past 64 KiB ([#700](https://github.com/mimiskelda/hoddmimir/issues/700)) ([ec5b936](https://github.com/mimiskelda/hoddmimir/commit/ec5b9367073a7b2dff10140abd84b345e82bfea9))

## [2.7.0](https://github.com/mimiskelda/hoddmimir/compare/sindri-v2.6.0...sindri-v2.7.0) (2026-12-02)


### Features

* **build-rules:** run zig_test as a cached action seeded by a zig_cache archive ([#509](https://github.com/mimiskelda/hoddmimir/issues/509)) ([69b38d8](https://github.com/mimiskelda/hoddmimir/commit/69b38d8fc600c53495b655e5e4c87ea71901d16b))
* **build-rules:** rust_static_library, a C-ABI Rust staticlib linked into Zig ([#466](https://github.com/mimiskelda/hoddmimir/issues/466)) ([c368439](https://github.com/mimiskelda/hoddmimir/commit/c368439ab59e29f79d0014a01b8046ea0d4301b6))
* **sindri:** --keep-going builds and runs everything not downstream of a failure ([#507](https://github.com/mimiskelda/hoddmimir/issues/507)) ([ff244ef](https://github.com/mimiskelda/hoddmimir/commit/ff244efc19bf6adab89d89045bb4a553f40f6ecd)), closes [#499](https://github.com/mimiskelda/hoddmimir/issues/499)
* **sindri:** cargo_crates, a Cargo.lock crate store in the CAS ([#451](https://github.com/mimiskelda/hoddmimir/issues/451)) ([fdd674f](https://github.com/mimiskelda/hoddmimir/commit/fdd674f706ae7c9e2e6a2b74155f934ad46aa34a)), closes [#427](https://github.com/mimiskelda/hoddmimir/issues/427)
* **sindri:** graph queries (deps, rdeps, paths, owner, set operations) and DOT output ([#510](https://github.com/mimiskelda/hoddmimir/issues/510)) ([d45c888](https://github.com/mimiskelda/hoddmimir/commit/d45c888bdcc3ef8c0a2665fe22f3c0a42b11f8aa))
* **sindri:** live progress tree on the terminal (std.Progress) ([#534](https://github.com/mimiskelda/hoddmimir/issues/534)) ([e76092a](https://github.com/mimiskelda/hoddmimir/commit/e76092aca2577a2d6246bd738c173d4c3af12558))
* **sindri:** multi-archive toolchains and the pinned Rust 1.100.0 toolchain ([#438](https://github.com/mimiskelda/hoddmimir/issues/438)) ([42dba9b](https://github.com/mimiskelda/hoddmimir/commit/42dba9ba97dbdb13b4490f2c638638a9ad66b893)), closes [#426](https://github.com/mimiskelda/hoddmimir/issues/426)
* **sindri:** print successful actions' stdout and stderr and replay them on a cache hit ([#508](https://github.com/mimiskelda/hoddmimir/issues/508)) ([5c20609](https://github.com/mimiskelda/hoddmimir/commit/5c2060994c6f08ad8c4146591b6c032c968be450))
* **sindri:** remote execution stages in the progress tree ([#545](https://github.com/mimiskelda/hoddmimir/issues/545)) ([7eef620](https://github.com/mimiskelda/hoddmimir/commit/7eef620935c1b75f3451951b9608119f4811c226))
* **sindri:** retry flaky tests up to a per-target attempt count ([#514](https://github.com/mimiskelda/hoddmimir/issues/514)) ([10333b8](https://github.com/mimiskelda/hoddmimir/commit/10333b8d06c463f266ea8a82857fffd914f810d9))
* **sindri:** select targets by the providers a rule declares ([#541](https://github.com/mimiskelda/hoddmimir/issues/541)) ([d9e4213](https://github.com/mimiskelda/hoddmimir/commit/d9e42135b1d198831662cec7c2390c2bb33d7edb))
* **sindri:** share the CAS, action cache, rule caches and toolchains across worktrees ([#558](https://github.com/mimiskelda/hoddmimir/issues/558)) ([74e59b8](https://github.com/mimiskelda/hoddmimir/commit/74e59b8212023b369aa01b53b933d729d66e3269))
* **sindri:** sindri test runs the selected tests and prints a pass/fail/cached summary ([#512](https://github.com/mimiskelda/hoddmimir/issues/512)) ([fd08e72](https://github.com/mimiskelda/hoddmimir/commit/fd08e721adc7dc65a0b1715e19cd7b3517fbf526)), closes [#505](https://github.com/mimiskelda/hoddmimir/issues/505)
* **sindri:** zig child subtrees in the progress tree through ZIG_PROGRESS ([#557](https://github.com/mimiskelda/hoddmimir/issues/557)) ([57da887](https://github.com/mimiskelda/hoddmimir/commit/57da887a6bc12497155f4d20e4765b92c9c8dfc0)), closes [#531](https://github.com/mimiskelda/hoddmimir/issues/531)
* **sync-rust:** a sindri sync resolver that derives Rust targets from Cargo.toml ([#469](https://github.com/mimiskelda/hoddmimir/issues/469)) ([cbf730e](https://github.com/mimiskelda/hoddmimir/commit/cbf730e7e0ede4163e0d2e33818e523dc61c40d6))


### Bug Fixes

* remove the causes of Sindri-area flakes (buf_breaking base drift, non-atomic sindri-out, sleep during validate, toolchain fetch retry) ([#559](https://github.com/mimiskelda/hoddmimir/issues/559)) ([876c417](https://github.com/mimiskelda/hoddmimir/commit/876c417faa97984ef580e625b7f796200c69560e))


### Performance Improvements

* **build-rules:** link curl's C libraries from a cached zig_install action in Zig tests ([#543](https://github.com/mimiskelda/hoddmimir/issues/543)) ([c7aa6ed](https://github.com/mimiskelda/hoddmimir/commit/c7aa6ed62588f5162d78914f7ea73c5b43ad06f8)), closes [#513](https://github.com/mimiskelda/hoddmimir/issues/513)
* **sindri:** bind toolchains at a fixed path in the Linux sandbox ([#511](https://github.com/mimiskelda/hoddmimir/issues/511)) ([5f78ca2](https://github.com/mimiskelda/hoddmimir/commit/5f78ca240e1387cc5f64e4bfc7600f68eddbd06f))
* **sindri:** sync builds its resolvers through the remote cache, together, seeded ([#546](https://github.com/mimiskelda/hoddmimir/issues/546)) ([6e950ac](https://github.com/mimiskelda/hoddmimir/commit/6e950acc08eb59e531c73a4cc2e6d065980e806c))

## [2.6.0](https://github.com/mimiskelda/hoddmimir/compare/sindri-v2.5.0...sindri-v2.6.0) (2026-12-01)


### Features

* **ci:** use the Draupnir remote cache in CI ([#418](https://github.com/mimiskelda/hoddmimir/issues/418)) ([fe5806d](https://github.com/mimiskelda/hoddmimir/commit/fe5806d514db29ca7f79afe7262e84b701a998b6))
* **sindri:** skip git-ignored files when sync reads resolver inputs ([#419](https://github.com/mimiskelda/hoddmimir/issues/419)) ([07d88a0](https://github.com/mimiskelda/hoddmimir/commit/07d88a0f5368d4a9d970535ecb6b86fbc5864ebd)), closes [#365](https://github.com/mimiskelda/hoddmimir/issues/365)

## [2.5.0](https://github.com/mimiskelda/hoddmimir/compare/sindri-v2.4.0...sindri-v2.5.0) (2026-11-30)


### Features

* **sindri:** keep the srcs of existing targets in line with the resolver in sync ([#367](https://github.com/mimiskelda/hoddmimir/issues/367)) ([59ad0aa](https://github.com/mimiskelda/hoddmimir/commit/59ad0aad44ae397e99cc27674da976b42937774b))
* **sindri:** reserved all-packages tag for --affected root-package Bun targets ([#363](https://github.com/mimiskelda/hoddmimir/issues/363)) ([2bd196b](https://github.com/mimiskelda/hoddmimir/commit/2bd196bcd17d0457bf469d85ad656f47da1d9eed))
* **sindri:** send the action timeout to REAPI workers under --remote-executor ([#359](https://github.com/mimiskelda/hoddmimir/issues/359)) ([632eba5](https://github.com/mimiskelda/hoddmimir/commit/632eba54b4cb299b6077c717b87194fd78ca6c6d)), closes [#282](https://github.com/mimiskelda/hoddmimir/issues/282)
* **sindri:** skip node_modules/ and directory symlinks in globs, add glob excludes ([#366](https://github.com/mimiskelda/hoddmimir/issues/366)) ([1b0cf32](https://github.com/mimiskelda/hoddmimir/commit/1b0cf32b5d191d10749c47868c1127b50679672e))
* **sindri:** stay within Draupnir's FindMissingBlobs rate limit when uploading ([#386](https://github.com/mimiskelda/hoddmimir/issues/386)) ([f23e88f](https://github.com/mimiskelda/hoddmimir/commit/f23e88fb536198b127cef162beaea9f0321dd174)), closes [#308](https://github.com/mimiskelda/hoddmimir/issues/308)
* **sindri:** stream ByteStream uploads and downloads instead of buffering whole blobs ([#372](https://github.com/mimiskelda/hoddmimir/issues/372)) ([c6194b9](https://github.com/mimiskelda/hoddmimir/commit/c6194b981541d4776edae19584cf18a0d286697c)), closes [#264](https://github.com/mimiskelda/hoddmimir/issues/264)
* **sync-typescript:** derive deps for targets that name TypeScript no library owns ([#370](https://github.com/mimiskelda/hoddmimir/issues/370)) ([03f9770](https://github.com/mimiskelda/hoddmimir/commit/03f9770ccc7d6998170563800d8bc2b9a166234a)), closes [#319](https://github.com/mimiskelda/hoddmimir/issues/319)


### Bug Fixes

* **sindri:** name the CURLcode and libcurl's error text when a remote cache call fails ([#358](https://github.com/mimiskelda/hoddmimir/issues/358)) ([8079972](https://github.com/mimiskelda/hoddmimir/commit/8079972eeca5480ee6be113fe430447acb06488d)), closes [#327](https://github.com/mimiskelda/hoddmimir/issues/327)
* **sindri:** stop benchmark-gate wall-time false alarms from runner noise ([#383](https://github.com/mimiskelda/hoddmimir/issues/383)) ([c098688](https://github.com/mimiskelda/hoddmimir/commit/c09868883cb30fd7f62737ddbc66a82707e27e99)), closes [#376](https://github.com/mimiskelda/hoddmimir/issues/376)

## [2.4.0](https://github.com/mimiskelda/hoddmimir/compare/sindri-v2.3.0...sindri-v2.4.0) (2026-11-29)


### Features

* **regent:** prompt idle agents to rebase when the default branch moves ([#300](https://github.com/mimiskelda/hoddmimir/issues/300)) ([fe2c405](https://github.com/mimiskelda/hoddmimir/commit/fe2c405e6268085bfbbc69531ccc5322aac09d3f))
* **sindri:** add sindri sync with Wasm resolver plugins ([#295](https://github.com/mimiskelda/hoddmimir/issues/295)) ([f71faea](https://github.com/mimiskelda/hoddmimir/commit/f71faea5f052959139d5919dfce649ddc5fdc33f))
* **sindri:** chunk remote cache batch calls to 500 entries and pause on rate limits ([#312](https://github.com/mimiskelda/hoddmimir/issues/312)) ([316f2dc](https://github.com/mimiskelda/hoddmimir/commit/316f2dc156d528fbd4cef16a28f0bf226c2dbd36))


### Performance Improvements

* **sindri:** compile Sindri once per native build by giving the launcher :native's flags ([#279](https://github.com/mimiskelda/hoddmimir/issues/279)) ([e8cb0d1](https://github.com/mimiskelda/hoddmimir/commit/e8cb0d177652766bfc9fb5846b15f91f155c8897)), closes [#231](https://github.com/mimiskelda/hoddmimir/issues/231)

## [2.3.0](https://github.com/mimiskelda/hoddmimir/compare/sindri-v2.2.0...sindri-v2.3.0) (2026-11-29)


### Features

* **sindri:** add --remote-cache, a cache-only mode over native gRPC ([#221](https://github.com/mimiskelda/hoddmimir/issues/221)) ([643e7d0](https://github.com/mimiskelda/hoddmimir/commit/643e7d0fc02c27c70c4ee5144a6c180bd3b9ed56)), closes [#191](https://github.com/mimiskelda/hoddmimir/issues/191)
* **sindri:** add a gRPC-web transport with bearer auth and timeouts ([#219](https://github.com/mimiskelda/hoddmimir/issues/219)) ([8fa79bb](https://github.com/mimiskelda/hoddmimir/commit/8fa79bbb29e7a1d9f85ced6bed5c7ffcaca1b7d5))
* **sindri:** add the HTTP blob path and --remote-cache-transport ([#268](https://github.com/mimiskelda/hoddmimir/issues/268)) ([fdd012f](https://github.com/mimiskelda/hoddmimir/commit/fdd012f4cf4761c2662ad638c409e38c63646bbd))
* **sindri:** attribute --affected lockfile changes to the packages whose dependencies changed ([#288](https://github.com/mimiskelda/hoddmimir/issues/288)) ([7ab178f](https://github.com/mimiskelda/hoddmimir/commit/7ab178f4ce8dd978bf63ba80f8be8b15dafb67e5)), closes [#266](https://github.com/mimiskelda/hoddmimir/issues/266)
* **sindri:** compare benchmarks between base and head in CI and gate regressions on the owner's sign-off ([#180](https://github.com/mimiskelda/hoddmimir/issues/180)) ([6903a36](https://github.com/mimiskelda/hoddmimir/commit/6903a36a5d1b31932c2ef1e0c478ac0e92671bc7))
* **sindri:** install Bun dependencies offline from a store fetched from bun.lock ([#225](https://github.com/mimiskelda/hoddmimir/issues/225)) ([afc46d4](https://github.com/mimiskelda/hoddmimir/commit/afc46d4a7971f74052e57802f35783d6f1b9aeb4)), closes [#110](https://github.com/mimiskelda/hoddmimir/issues/110)
* **sindri:** kill an action at its timeout with its process group and name the target ([#283](https://github.com/mimiskelda/hoddmimir/issues/283)) ([ee448ea](https://github.com/mimiskelda/hoddmimir/commit/ee448ea18351618bb75d17364c7e688abfe268f7))

## [2.2.0](https://github.com/mimiskelda/hoddmimir/compare/sindri-v2.1.0...sindri-v2.2.0) (2026-11-29)


### Features

* **sindri:** add --trace, a Chrome trace of phases, targets and actions ([#185](https://github.com/mimiskelda/hoddmimir/issues/185)) ([5d3564f](https://github.com/mimiskelda/hoddmimir/commit/5d3564f7174fecf7b8085845472fa2ee8a34ae74))
* **sindri:** add a JSON profile, deterministic counters and a benchmark target ([#164](https://github.com/mimiskelda/hoddmimir/issues/164)) ([3c7db41](https://github.com/mimiskelda/hoddmimir/commit/3c7db41bb1cca2f4664a0a1fe58f4934258308d5))
* **sindri:** build libcurl, nghttp2 and Mbed TLS from pinned sources ([#173](https://github.com/mimiskelda/hoddmimir/issues/173)) ([587f846](https://github.com/mimiskelda/hoddmimir/commit/587f846ae467cf5e08893cad6a11948ead6b9f82))

## [2.1.0](https://github.com/mimiskelda/hoddmimir/compare/sindri-v2.0.0...sindri-v2.1.0) (2026-11-29)


### Features

* **build-rules:** run bun_* rules as cached, hermetic actions ([#117](https://github.com/mimiskelda/hoddmimir/issues/117)) ([fdc5d38](https://github.com/mimiskelda/hoddmimir/commit/fdc5d380559322f3ceffc697182f8c931d4d2566))
* **sindri:** publish prebuilt binaries per source hash from main ([#131](https://github.com/mimiskelda/hoddmimir/issues/131)) ([9e61cba](https://github.com/mimiskelda/hoddmimir/commit/9e61cba0f9d49bd43bcb8adefa38155e0685c6c4)), closes [#125](https://github.com/mimiskelda/hoddmimir/issues/125) [#124](https://github.com/mimiskelda/hoddmimir/issues/124)


### Bug Fixes

* **sindri:** build release binaries for a baseline CPU and say why a prebuilt binary is rejected ([#133](https://github.com/mimiskelda/hoddmimir/issues/133)) ([59466fe](https://github.com/mimiskelda/hoddmimir/commit/59466fe4b7316174ce136e9099106a722e6e8c7e)), closes [#121](https://github.com/mimiskelda/hoddmimir/issues/121)

## [2.0.0](https://github.com/mimiskelda/hoddmimir/compare/sindri-v1.1.0...sindri-v2.0.0) (2026-11-28)


### ⚠ BREAKING CHANGES

* **build-rules:** rules must be written in the Roc 0.1 language, the platform's JSON module is JsonValue, and a rule reads the target's package as input.pkg.
* **sindri:** `sindri query` now prints the selected labels, one per line, by default. Use `--output=graph` for the previous resolved-graph JSON, or `--output=json` for the labels plus selection stats and the affected inputs. The `pipeline` options take `target_labels` instead of `target_label`, and `RunSummary` reports per-target `results`.
* Node and pnpm are no longer provisioned or used, and //:workflow-node is renamed //:workflow-script (it runs bun). The oxlint, scriptc_binary, ts_check, ts_test and workflow_node rules are removed. The published packages ship a bundled dist/index.js.
* **sindri:** Sindri no longer ships built-in rules. WORKSPACE.kdl must set `rules_dir`, and every rule used in BUILD.kdl must exist there as `<rule>.roc` built on a protocol v2 platform such as libs/roc/build-rules/platform.

### Features

* **sindri:** evaluate every rule through the Roc RuleEngine ([9977c31](https://github.com/mimiskelda/hoddmimir/commit/9977c31252a1792b183a0ed003bdc2584a25ea46))
* **sindri:** pinned hermetic toolchains ([#67](https://github.com/mimiskelda/hoddmimir/issues/67)) ([177fd11](https://github.com/mimiskelda/hoddmimir/commit/177fd1136bca77acbe462bef6b23124e13a0927a))
* **sindri:** print phase timings with SINDRI_PROFILE=1 ([bd349a1](https://github.com/mimiskelda/hoddmimir/commit/bd349a1a997759d95978603acf308b09a0189e6f))
* **sindri:** select targets by pattern, tag, kind and --affected ([c7b0007](https://github.com/mimiskelda/hoddmimir/commit/c7b0007daa49d7f7300266e9a5ef88a43f6e384a))
* use prebuilt Sindri binaries in the launcher, compiling otherwise ([#61](https://github.com/mimiskelda/hoddmimir/issues/61)) ([1dd076a](https://github.com/mimiskelda/hoddmimir/commit/1dd076a292f5fc5eda0c2eb926b32cfb2011c319))


### Bug Fixes

* **sindri:** allow rules_dir outside the workspace ([dadc81b](https://github.com/mimiskelda/hoddmimir/commit/dadc81b746a93b446dde542b997fb48c5f821b95))
* **sindri:** extract zip, tar.gz, tar.xz and tar.zst archives natively ([74cdee4](https://github.com/mimiskelda/hoddmimir/commit/74cdee477685ed879b05fbd20be59cdf137b4ea2))
* **sindri:** show a failed action's command, exit code and output ([a9f3683](https://github.com/mimiskelda/hoddmimir/commit/a9f36831328b2448915910f3c35cc5d8360f98e7))
* **sindri:** stream stdout and stderr instead of positional writes ([e776ffe](https://github.com/mimiskelda/hoddmimir/commit/e776ffe79a33797a6ddc4b3ec28f8bbddc3e5900))


### Performance Improvements

* **sindri:** batch rule-eval memo hits and compile lookups ([f1c831f](https://github.com/mimiskelda/hoddmimir/commit/f1c831fd16eabf2e4b5348e9ec418ef26b1ee102))
* **sindri:** compile rule modules once and key the eval memo on content ([6ad9665](https://github.com/mimiskelda/hoddmimir/commit/6ad9665bb557b564adb5b168b5b47c2dca62c20c))
* **sindri:** hash sources before copying and cache their stat digests ([797fa6e](https://github.com/mimiskelda/hoddmimir/commit/797fa6e1747972f57a3aa04a4d199a269fdd9cc3))
* **sindri:** serve eval-pack hits from the loaded file without copying ([d2b942a](https://github.com/mimiskelda/hoddmimir/commit/d2b942a9313a8ef9381310d77bbe6b6eab1e9241))
* **sindri:** skip redundant work when staging sandbox inputs ([5960c02](https://github.com/mimiskelda/hoddmimir/commit/5960c02889d9a269171510d5b43faf44559e30ab))


### Code Refactoring

* **build-rules:** port the Roc rules to the Roc 0.1.0-RC2 compiler ([#57](https://github.com/mimiskelda/hoddmimir/issues/57)) ([ec5ea7f](https://github.com/mimiskelda/hoddmimir/commit/ec5ea7f723a7358fb63046a06122d21fbc718c03))


### Build System

* make Bun canary the only JavaScript/TypeScript tool ([d96b586](https://github.com/mimiskelda/hoddmimir/commit/d96b586f7c5befa8eb14ed23f581b105840a3297))

## [1.1.0](https://github.com/mimiskelda/hoddmimir/compare/sindri-v1.0.0...sindri-v1.1.0) (2026-11-26)


### Features

* **sindri:** add Action IR, Wasmtime Roc host, rule caching, and sample Roc rules ([01a4507](https://github.com/mimiskelda/hoddmimir/commit/01a450762e19dc3664b9d846af5516c651b4775e))
* **sindri:** add ActionCache, SandboxExecutor, parallel DAG scheduler, and build/run CLI ([a58c71a](https://github.com/mimiskelda/hoddmimir/commit/a58c71a07b71e35aaa3615c8230b496e8dd11cb1))
* **sindri:** add REAPI v2 distributed execution and Build Without the Bytes ([f0cfc2a](https://github.com/mimiskelda/hoddmimir/commit/f0cfc2a956f7fb8973e5ae03c815dad85881acf3))
* **sindri:** replace Pants with Sindri on-the-fly launcher and rules ([55415e9](https://github.com/mimiskelda/hoddmimir/commit/55415e9546684242aec295c95413dec64debdbd7))


### Bug Fixes

* **ci:** repair setup-sindri wasmtime extraction, scriptc native build, and npm publish filtering ([704d929](https://github.com/mimiskelda/hoddmimir/commit/704d9294cf235f408b68af540aaf372d2a6c1931))

## 1.0.0 (2026-11-26)


### Features

* **sindri:** add local CAS, Merkle trees, depset DAG, and external fetcher ([598664e](https://github.com/mimiskelda/hoddmimir/commit/598664e03a5f7fd59d0a3f627ec6f96513d94a8f))
* **sindri:** add Zig KDL parser, WORKSPACE.kdl, and Sindri target loader ([337e677](https://github.com/mimiskelda/hoddmimir/commit/337e677fae208050f002aa2fba923e090d23e6ca))


### Bug Fixes

* **release:** add release-please markers for Zig projects and ignore BUILD.kdl ([#18](https://github.com/mimiskelda/hoddmimir/issues/18)) ([566ed15](https://github.com/mimiskelda/hoddmimir/commit/566ed150faeeb414b13ea2b4973d1b65476ce0f5))
