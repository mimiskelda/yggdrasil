# Zig cross fixture

A small Zig program that prints the platform it was built for and a sum. It is the end-to-end test of `zig_compile`'s `target` attribute ([Cross-compiling Zig binaries](../build-rules/README.md#cross-compiling-zig-binaries)). As a `*-fixture`, it is not a release-please component.

- `:cross-fixture` builds it for the platform `--os`/`--arch` select (the host by default): `x86_64-linux-musl`, `aarch64-linux-musl` or `aarch64-macos.15.0`. `:smoke` runs it, on the host only. `:release-asset` stages `dist/release-assets/zig-cross-fixture-<os>-<arch>` straight from the binary, so it works for every platform from any host, and `:release-asset-check` checks its checksum.
- `:linux-x64`, `:linux-arm64` and `:darwin-arm64` cross-compile it, pure Zig, for those three targets on any host. `:linux-arm64-gnu-libc` and `:darwin-arm64-libc` build it with `-Dlibc=true`, which links libc and calls it, against glibc 2.31 and macOS's `libSystem`, with no sysroot or SDK. `:check` checks each file's header: ELF with `e_machine` x86-64 or AArch64, or an arm64 Mach-O.

```sh
./sindri test //libs/zig/cross-fixture:all
./sindri run --os macos --arch aarch64 //libs/zig/cross-fixture:release-asset
```
