# Static library fixture

The end-to-end test of the `rust_static_library` build rule ([Rust rules](../../roc/build-rules/README.md#rust)), not a library to depend on (`publish = false`). `release-please.json` registers it as a `simple` component only because every `libs/<lang>/<name>` needs a release marker.

- `src/lib.rs`: a C ABI over `serde_json` (`fixture_sum_json`, `fixture_panic`), following the crate rules for Zig: every exported function runs in `catch_unwind` and returns an error code. serde's derive macro and build scripts make Cargo link host programs while it builds for the target.
- `zig/`: a Zig program and tests that declare the functions with `extern fn` and link the archive through the `-Drust-fixture=<path>` option `zig_compile` and `zig_test` set.

```sh
./sindri run //libs/rust/staticlib-fixture/zig:test              # the Zig tests against the host archive
./sindri run //libs/rust/staticlib-fixture/zig:smoke             # the host program
./sindri run //libs/rust/staticlib-fixture/zig:check-linux-x64   # cross-linked for x86_64 Linux (glibc 2.31), checked to be an x86_64 ELF
```

The archives go to `dist/libs/rust/staticlib-fixture/`. Every Cargo build runs offline from the rust plugin's `cargo_crates` store.
