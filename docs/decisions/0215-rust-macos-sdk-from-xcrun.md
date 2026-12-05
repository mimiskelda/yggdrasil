# 0215. Rust actions find the macOS SDK with xcrun

- Status: Accepted
- Date: 2026-12-04

## Context

The Rust rules link with `zig cc -target <zig target>` (decision 0083). With an explicit `-target`, Zig does not search the macOS SDK, so a crate that links an Apple framework or an SDK library (native-tls needs Security, CoreFoundation and iconv) fails on darwin: `unable to find system framework "Security"; searched paths: none` (#1010). `--sysroot` does not help: it prefixes every path, the toolchain's included.

The SDK is host state. Nothing in Sindri passes it to actions, and an action key does not cover it. The Zig rules already accept that: `libs/zig/curl`'s build asks Zig's `std.zig.system.darwin.getSdk` (which runs `xcrun`) for the SDK and adds its `System/Library/Frameworks` and `usr/lib`, and decision 0098 records that no key covers it, like the `/usr/bin` tools actions call.

## Decision

The `zig-cc` wrapper the Rust rules write resolves the SDK in the action, as the Zig rules do: for an Apple target (`*-macos`) it runs `xcrun --sdk macosx --show-sdk-path` and appends `-F<sdk>/System/Library/Frameworks -L<sdk>/usr/lib` to the arguments. Appended, so a crate's own `-L` (a vendored library) wins over the SDK's. When `xcrun` fails it adds nothing, as `getSdk` returning nothing does, and a framework link fails with Zig's message. For any other target it adds nothing, so Linux builds and cross builds from darwin to Linux are unchanged.

A crate needs no BUILD.kdl change: `#[link(name = "Security", kind = "framework")]` (or a dependency's) is enough.

`libs/rust/binary-fixture` proves it: on macOS its binary links CoreFoundation, Security and the SDK's iconv, and a test calls all three.

## Alternatives rejected

- **The SDK path as a declared input or environment value** (a `WORKSPACE.kdl` setting or a toolchain): it would key the SDK, but needs a new engine or workspace feature, and the Zig rules would still read it unkeyed. Rejected for consistency with 0098; revisit both together if SDK drift ever causes a wrong cache hit.
- **Resolving the SDK once in the action prelude and exporting it**: one `xcrun` per action instead of per `zig cc` call, but a new environment variable reaches Cargo's build scripts, and keeping it in the wrapper keeps the change in one place. `xcrun` answers from its cache in about 10 ms.
- **`--sysroot`**: prefixes every search path, so Zig's own libc and runtime are no longer found.
- **Dropping `-target` for the host**: Zig would detect the SDK, but would also build for the native CPU, so outputs would differ between machines.

## Consequences

- On darwin, Rust actions read the host SDK, which no key covers; two Macs with different SDKs share cache entries, as for the Zig rules. The remote key separates operating systems, not SDK versions.
- A Mac without the Command Line Tools still builds pure Rust; only framework links fail.
- The prebuilt `zig cc` runtime (decision 0096) is built through the same wrapper, so the added flags do not make Zig rebuild it.

## Links

- #1010, Brokkr #478; decisions [0083](0083-rust-in-sindri.md), [0096](0096-prebuilt-zig-cc-runtime.md), [0098](0098-cached-zig-test-actions.md).
- `libs/roc/build-rules/platform/Rust.roc`, `libs/rust/binary-fixture`, `libs/zig/curl/build.zig`.
