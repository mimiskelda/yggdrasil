# Cross fixture

The end-to-end test of cross-compiling a `rust_binary` and staging it as a `release_asset` ([Rust rules](../../roc/build-rules/README.md#rust)), not a program to use (`publish = false`). `release-please.json` registers it as a `simple` component only because every `libs/<lang>/<name>` needs a release marker.

- `src/main.rs`: prints its platform and a sum computed in C.
- `build.rs`, `csrc/sum.c`: the C source, compiled by the `cc` crate with the action's `zig cc` for the Cargo target.
- `BUILD.kdl`: `:cross-fixture` builds for the platform `--os`/`--arch` select (`target` by `select`); `:cross-fixture-linux-x64` and `:cross-fixture-linux-arm64` build both Linux targets on any host, and `:check-linux` checks that they are ELF executables for their architecture.

```sh
./sindri run //libs/rust/cross-fixture:release-asset   # build, smoke-test, stage dist/release-assets/cross-fixture-<os>-<arch>
./sindri run //libs/rust/cross-fixture:check-linux     # cross-compile both Linux binaries and check their format
bun .github/actions/native-build/native-build.mjs --os darwin --arch arm64 --mode check --project cross-fixture
```
