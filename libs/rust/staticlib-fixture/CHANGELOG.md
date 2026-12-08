# Changelog

## [2.0.0](https://github.com/mimiskelda/yggdrasil/compare/rust-staticlib-fixture-v1.1.0...rust-staticlib-fixture-v2.0.0) (2026-12-08)


### ⚠ BREAKING CHANGES

* **sindri:** the module now exports sindri_plugin and offers store protocol 2, which a Sindri without plugin store protocol 2 refuses.

### Features

* **sindri:** cargo_crates becomes a store of the rust plugin ([#92](https://github.com/mimiskelda/yggdrasil/issues/92)) ([31d8be4](https://github.com/mimiskelda/yggdrasil/commit/31d8be48b5e78222c8d001f3af11ad73b7e1fa5b))

## [1.1.0](https://github.com/mimiskelda/hoddmimir/compare/rust-staticlib-fixture-v1.0.0...rust-staticlib-fixture-v1.1.0) (2026-12-04)


### Features

* **build-rules:** prebuild crates.io dependencies once per action kind (rust_deps) ([#745](https://github.com/mimiskelda/hoddmimir/issues/745)) ([c2014c4](https://github.com/mimiskelda/hoddmimir/commit/c2014c4434d5b66bf289e387417f3f9eed8dfde6))
* **sindri:** built-in behaviours CheckInfo, FixInfo, PublishInfo, ServeInfo and split check-mode rules ([#565](https://github.com/mimiskelda/hoddmimir/issues/565)) ([7b1a246](https://github.com/mimiskelda/hoddmimir/commit/7b1a24635c079ffa32aadb47babbc2d5f4c06095))
* **sindri:** retire the manual, ci= and all-packages tags for providers ([#611](https://github.com/mimiskelda/hoddmimir/issues/611)) ([7ca946a](https://github.com/mimiskelda/hoddmimir/commit/7ca946acab10054135504aa0c1aa01bc05c72474))

## 1.0.0 (2026-12-02)


### Features

* **build-rules:** run zig_test as a cached action seeded by a zig_cache archive ([#509](https://github.com/mimiskelda/hoddmimir/issues/509)) ([69b38d8](https://github.com/mimiskelda/hoddmimir/commit/69b38d8fc600c53495b655e5e4c87ea71901d16b))
* **build-rules:** rust_fmt and rust_clippy ([#468](https://github.com/mimiskelda/hoddmimir/issues/468)) ([e54ba89](https://github.com/mimiskelda/hoddmimir/commit/e54ba890d377bfea5b2127dc53f77f75b0ba6231))
* **build-rules:** rust_static_library, a C-ABI Rust staticlib linked into Zig ([#466](https://github.com/mimiskelda/hoddmimir/issues/466)) ([c368439](https://github.com/mimiskelda/hoddmimir/commit/c368439ab59e29f79d0014a01b8046ea0d4301b6))
* **rust:** release Rust crates with release-please and document the crate layout ([#485](https://github.com/mimiskelda/hoddmimir/issues/485)) ([2f5130d](https://github.com/mimiskelda/hoddmimir/commit/2f5130d875b3d494e3e5659d1e6609e9564c4c1b))
* **sync-rust:** a sindri sync resolver that derives Rust targets from Cargo.toml ([#469](https://github.com/mimiskelda/hoddmimir/issues/469)) ([cbf730e](https://github.com/mimiskelda/hoddmimir/commit/cbf730e7e0ede4163e0d2e33818e523dc61c40d6))


### Performance Improvements

* **build-rules:** Rust actions unpack a prebuilt zig cc runtime ([#496](https://github.com/mimiskelda/hoddmimir/issues/496)) ([d9108e5](https://github.com/mimiskelda/hoddmimir/commit/d9108e5fc5182a72c767c872f6b9f2f879c21288)), closes [#484](https://github.com/mimiskelda/hoddmimir/issues/484)
