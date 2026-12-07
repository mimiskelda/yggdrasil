# Sindri's build.zig checks for wasmtime.h before compiling

- Status: Accepted
- Date: 2026-12-07

## Context

`apps/sindri/build.zig` takes the Wasmtime C API from `-Dwasmtime-prefix` or, without it, from the first of `/opt/homebrew/opt/wasmtime`, `/usr/local/opt/wasmtime` and `/usr/local` that has `include/wasmtime.h`. When none had it, it fell back to `/opt/homebrew/opt/wasmtime` on every host, and the build failed in translate-c with `FileNotFound /opt/homebrew/opt/wasmtime/include/wasmtime.h`, on Linux too. That message hid the real cause of the CI break fixed in [the launcher cache record](2026-12-07-sindri-launcher-cache-in-default-directory.md): the job had not installed Wasmtime. The issue is hoddmimir issue 1078.

## Decision

- The default prefixes depend on the build host: the three above on macOS, `/usr/local` alone elsewhere. No Homebrew path is tried or named off macOS.
- `build.zig` checks for `<prefix>/include/wasmtime.h`, for an explicit `-Dwasmtime-prefix` as for the defaults. When it is missing, translate-c depends on a `Fail` step whose message names the header or the prefixes searched, how the prefix was chosen (`-Dwasmtime-prefix`, or the host's defaults) and how to install Wasmtime or set the prefix. Only steps that compile against Wasmtime fail; `zig build --help` and steps that do not need it still work.
- Zig 0.17 caches the configure phase. Each probe records what it saw: a header it found with `dependOnFileMetadata`; for a missing one, the nearest path that exists (the header if it is a directory, or an ancestor) with `dependOnDirectoryMetadata`, or `dependOnFileMetadata` when it is a file, such as a prefix that names a file. Installing or removing Wasmtime there then reruns the configure phase instead of replaying a stale result.

## Alternatives rejected

- An environment variable for the prefix (the `./sindri` launcher passes no `-D` options): Zig 0.17 does not key its configure cache on the environment, so reading one would need `poisonCache` and rerun the configure phase on every `zig build`. Nothing needs it yet: CI and the toolchain actions pass `-Dwasmtime-prefix` or install into a default prefix.
- `std.process.fatal` in `build()`: it fails every step, `--help` included, on a machine without Wasmtime.
- Probing without recording configure dependencies, as before: a build that failed for want of Wasmtime kept failing from the configure cache after Wasmtime was installed.

## Consequences

- A build without Wasmtime fails with a message naming the prefix and how to set it, on macOS and Linux.
- Builds that find Wasmtime compile the same prefix as before. The found header's metadata is a configure dependency, so upgrading Wasmtime reruns the (cheap) configure phase.
- Denying read access to a prefix without changing the filesystem (a sandbox profile) is not tracked; the configure cache can then keep the earlier result until a tracked path changes.

## Links

- `apps/sindri/build.zig` (`resolveWasmtimePrefix`, `missingWasmtimeMessage`), `apps/sindri/README.md` ("Linking Wasmtime").
- hoddmimir issue 1078.
