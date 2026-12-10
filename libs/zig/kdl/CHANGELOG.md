# Changelog

## [2.0.0](https://github.com/mimiskelda/yggdrasil/compare/kdl-v1.4.0...kdl-v2.0.0) (2026-12-10)


### ⚠ BREAKING CHANGES

* **sindri:** a top-level WORKSPACE.kdl node Sindri does not read now fails the load, naming the node, its line and the accepted names. A workspace that still carries an obsolete node, such as an old top-level `sync` block, must remove it.

### Bug Fixes

* **sindri:** locate WORKSPACE.kdl and BUILD.kdl load errors and reject unknown workspace nodes ([#144](https://github.com/mimiskelda/yggdrasil/issues/144)) ([8630895](https://github.com/mimiskelda/yggdrasil/commit/86308959e57ec4838cfaf9a470728c5f4763ce3f))

## [1.4.0](https://github.com/mimiskelda/hoddmimir/compare/kdl-v1.3.0...kdl-v1.4.0) (2026-12-04)


### Features

* **sindri:** built-in behaviours CheckInfo, FixInfo, PublishInfo, ServeInfo and split check-mode rules ([#565](https://github.com/mimiskelda/hoddmimir/issues/565)) ([7b1a246](https://github.com/mimiskelda/hoddmimir/commit/7b1a24635c079ffa32aadb47babbc2d5f4c06095))
* **sindri:** retire the manual, ci= and all-packages tags for providers ([#611](https://github.com/mimiskelda/hoddmimir/issues/611)) ([7ca946a](https://github.com/mimiskelda/hoddmimir/commit/7ca946acab10054135504aa0c1aa01bc05c72474))

## [1.3.0](https://github.com/mimiskelda/hoddmimir/compare/kdl-v1.2.0...kdl-v1.3.0) (2026-12-02)


### Features

* **build-rules:** run zig_test as a cached action seeded by a zig_cache archive ([#509](https://github.com/mimiskelda/hoddmimir/issues/509)) ([69b38d8](https://github.com/mimiskelda/hoddmimir/commit/69b38d8fc600c53495b655e5e4c87ea71901d16b))

## [1.2.0](https://github.com/mimiskelda/hoddmimir/compare/kdl-v1.1.0...kdl-v1.2.0) (2026-11-29)


### Features

* **sindri:** add sindri sync with Wasm resolver plugins ([#295](https://github.com/mimiskelda/hoddmimir/issues/295)) ([f71faea](https://github.com/mimiskelda/hoddmimir/commit/f71faea5f052959139d5919dfce649ddc5fdc33f))

## [1.1.0](https://github.com/mimiskelda/hoddmimir/compare/kdl-v1.0.0...kdl-v1.1.0) (2026-11-26)


### Features

* **sindri:** replace Pants with Sindri on-the-fly launcher and rules ([55415e9](https://github.com/mimiskelda/hoddmimir/commit/55415e9546684242aec295c95413dec64debdbd7))

## 1.0.0 (2026-11-26)


### Features

* **sindri:** add Zig KDL parser, WORKSPACE.kdl, and Sindri target loader ([337e677](https://github.com/mimiskelda/hoddmimir/commit/337e677fae208050f002aa2fba923e090d23e6ca))


### Bug Fixes

* **release:** add release-please markers for Zig projects and ignore BUILD.kdl ([#18](https://github.com/mimiskelda/hoddmimir/issues/18)) ([566ed15](https://github.com/mimiskelda/hoddmimir/commit/566ed150faeeb414b13ea2b4973d1b65476ce0f5))
