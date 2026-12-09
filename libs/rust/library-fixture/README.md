# Library fixture

A workspace library crate for [`binary-fixture`](../binary-fixture/README.md), to test the `rust_library` and `rust_test` build rules ([Rust rules](../../roc/build-rules/README.md#rust)); not a library to depend on (`publish = false`). As a `*-fixture`, it is not a release-please component.

`src/lib.rs` builds a greeting with serde's derive macro, so Cargo builds and links a proc macro for the host.

```sh
./sindri run //libs/rust/library-fixture:test   # unit tests, offline
```
