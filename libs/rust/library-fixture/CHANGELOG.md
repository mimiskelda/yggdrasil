# Changelog

## [1.1.0](https://github.com/mimiskelda/hoddmimir/compare/rust-library-fixture-v1.0.0...rust-library-fixture-v1.1.0) (2026-12-04)


### Features

* **build-rules:** prebuild crates.io dependencies once per action kind (rust_deps) ([#745](https://github.com/mimiskelda/hoddmimir/issues/745)) ([c2014c4](https://github.com/mimiskelda/hoddmimir/commit/c2014c4434d5b66bf289e387417f3f9eed8dfde6))
* **sindri:** built-in behaviours CheckInfo, FixInfo, PublishInfo, ServeInfo and split check-mode rules ([#565](https://github.com/mimiskelda/hoddmimir/issues/565)) ([7b1a246](https://github.com/mimiskelda/hoddmimir/commit/7b1a24635c079ffa32aadb47babbc2d5f4c06095))
* **sindri:** retire the manual, ci= and all-packages tags for providers ([#611](https://github.com/mimiskelda/hoddmimir/issues/611)) ([7ca946a](https://github.com/mimiskelda/hoddmimir/commit/7ca946acab10054135504aa0c1aa01bc05c72474))

## 1.0.0 (2026-12-02)


### Features

* **build-rules:** rust_binary, rust_library, rust_test and the Cargo.lock check ([#467](https://github.com/mimiskelda/hoddmimir/issues/467)) ([f62ed73](https://github.com/mimiskelda/hoddmimir/commit/f62ed738c2eb6a23f9f517d992555ea20b3b1a06)), closes [#430](https://github.com/mimiskelda/hoddmimir/issues/430)
* **build-rules:** rust_fmt and rust_clippy ([#468](https://github.com/mimiskelda/hoddmimir/issues/468)) ([e54ba89](https://github.com/mimiskelda/hoddmimir/commit/e54ba890d377bfea5b2127dc53f77f75b0ba6231))
* **rust:** release Rust crates with release-please and document the crate layout ([#485](https://github.com/mimiskelda/hoddmimir/issues/485)) ([2f5130d](https://github.com/mimiskelda/hoddmimir/commit/2f5130d875b3d494e3e5659d1e6609e9564c4c1b))


### Performance Improvements

* **build-rules:** Rust actions unpack a prebuilt zig cc runtime ([#496](https://github.com/mimiskelda/hoddmimir/issues/496)) ([d9108e5](https://github.com/mimiskelda/hoddmimir/commit/d9108e5fc5182a72c767c872f6b9f2f879c21288)), closes [#484](https://github.com/mimiskelda/hoddmimir/issues/484)
