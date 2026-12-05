# Changelog

## [1.1.0](https://github.com/mimiskelda/hoddmimir/compare/rust-cross-fixture-v1.0.0...rust-cross-fixture-v1.1.0) (2026-12-04)


### Features

* **build-rules:** prebuild crates.io dependencies once per action kind (rust_deps) ([#745](https://github.com/mimiskelda/hoddmimir/issues/745)) ([c2014c4](https://github.com/mimiskelda/hoddmimir/commit/c2014c4434d5b66bf289e387417f3f9eed8dfde6))
* **sindri:** built-in behaviours CheckInfo, FixInfo, PublishInfo, ServeInfo and split check-mode rules ([#565](https://github.com/mimiskelda/hoddmimir/issues/565)) ([7b1a246](https://github.com/mimiskelda/hoddmimir/commit/7b1a24635c079ffa32aadb47babbc2d5f4c06095))
* **sindri:** retire the manual, ci= and all-packages tags for providers ([#611](https://github.com/mimiskelda/hoddmimir/issues/611)) ([7ca946a](https://github.com/mimiskelda/hoddmimir/commit/7ca946acab10054135504aa0c1aa01bc05c72474))

## 1.0.0 (2026-12-02)


### Features

* **build-rules:** cross-compile Rust binaries for Linux and stage them as release assets ([#475](https://github.com/mimiskelda/hoddmimir/issues/475)) ([82e379b](https://github.com/mimiskelda/hoddmimir/commit/82e379b358ff982e245c0fbcfb9f99b82742b5ac))


### Performance Improvements

* **build-rules:** Rust actions unpack a prebuilt zig cc runtime ([#496](https://github.com/mimiskelda/hoddmimir/issues/496)) ([d9108e5](https://github.com/mimiskelda/hoddmimir/commit/d9108e5fc5182a72c767c872f6b9f2f879c21288)), closes [#484](https://github.com/mimiskelda/hoddmimir/issues/484)
