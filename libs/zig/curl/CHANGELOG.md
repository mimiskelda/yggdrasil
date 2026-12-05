# Changelog

## [1.2.0](https://github.com/mimiskelda/hoddmimir/compare/curl-v1.1.0...curl-v1.2.0) (2026-12-04)


### Features

* **sindri:** built-in behaviours CheckInfo, FixInfo, PublishInfo, ServeInfo and split check-mode rules ([#565](https://github.com/mimiskelda/hoddmimir/issues/565)) ([7b1a246](https://github.com/mimiskelda/hoddmimir/commit/7b1a24635c079ffa32aadb47babbc2d5f4c06095))
* **sindri:** retire the manual, ci= and all-packages tags for providers ([#611](https://github.com/mimiskelda/hoddmimir/issues/611)) ([7ca946a](https://github.com/mimiskelda/hoddmimir/commit/7ca946acab10054135504aa0c1aa01bc05c72474))

## [1.1.0](https://github.com/mimiskelda/hoddmimir/compare/curl-v1.0.0...curl-v1.1.0) (2026-12-02)


### Features

* **build-rules:** run zig_test as a cached action seeded by a zig_cache archive ([#509](https://github.com/mimiskelda/hoddmimir/issues/509)) ([69b38d8](https://github.com/mimiskelda/hoddmimir/commit/69b38d8fc600c53495b655e5e4c87ea71901d16b))


### Performance Improvements

* **build-rules:** link curl's C libraries from a cached zig_install action in Zig tests ([#543](https://github.com/mimiskelda/hoddmimir/issues/543)) ([c7aa6ed](https://github.com/mimiskelda/hoddmimir/commit/c7aa6ed62588f5162d78914f7ea73c5b43ad06f8)), closes [#513](https://github.com/mimiskelda/hoddmimir/issues/513)

## 1.0.0 (2026-11-29)


### Features

* **sindri:** build libcurl, nghttp2 and Mbed TLS from pinned sources ([#173](https://github.com/mimiskelda/hoddmimir/issues/173)) ([587f846](https://github.com/mimiskelda/hoddmimir/commit/587f846ae467cf5e08893cad6a11948ead6b9f82))
