# Binary fixture

The end-to-end test of the `rust_binary` and `rust_test` build rules ([Rust rules](../../roc/build-rules/README.md#rust)), not a program to use (`publish = false`). As a `*-fixture`, it is not a release-please component.

- `src/main.rs`: prints the greeting for its first argument as JSON, from a workspace library crate ([`library-fixture`](../library-fixture/README.md)) and a crates.io crate (`serde_json`).
- `tests/cli.rs`: an integration test that runs the built binary.

```sh
./sindri run //libs/rust/binary-fixture   # build the binary into dist/libs/rust/binary-fixture/
./sindri run //libs/rust/binary-fixture:test    # unit and integration tests, offline
./sindri run //libs/rust/binary-fixture:smoke   # run the built binary once and check its output
```
