# Checked archives unpack within a budget

- Status: Accepted
- Date: 2026-12-09

## Context

A plugin store archive pinned by `checked` is unpacked before the plugin verifies it ([`2026-12-09-go-modules-from-a-plugin-store`](2026-12-09-go-modules-from-a-plugin-store.md)), so the bytes Sindri decompresses are whatever the registry served. Archives pinned by `sha256` or `integrity` are hashed before they are unpacked, so their content is what the lock file names. Extraction had no limit on the bytes or entries it writes, and accepted a zstd window of up to 1 GiB.

## Decision

`archive.extractWith` takes `Limits`: the bytes the archive may unpack, the entries it may read and directories it may create, the largest zstd window it allocates, and the heap the xz decompressor may hold (Zig's xz reader keeps everything it decompressed in memory). Each file entry's declared size (the tar header size or the zip uncompressed size, which the decompressor streams exactly) is charged before the file is created, and a tar's whole decompressed stream, headers and skipped entries included, may not exceed the same byte limit. Every entry counts, skipped ones included, and so does every directory an entry's path creates.

A `checked` archive is downloaded with at most 500 MiB and unpacks with `archive.unverified_limits`: 500 MiB, the limit Go's own module zips have (`golang.org/x/mod/zip`, `MaxZipFile`), 2^18 entries and directories, a 128 MiB zstd window, the largest the zstd CLI decodes without `--long`, and 1 GiB of xz decompressor memory. Going over fails the install with a diagnostic that names the archive, where it went over and the limits; nothing is published or indexed. Hash-pinned archives are hashed before they are unpacked and keep no byte, entry or memory limit and the 1 GiB zstd window.

## Alternatives rejected

- One limit for every archive: toolchain archives pinned by hash run to several GiB unpacked, and their content is already fixed by the lock file, so a limit there would break real toolchains without stopping an attacker.
- Counting only the bytes written: a tar entry that is skipped, or a header that carries data Sindri never writes, is still decompressed, so the tar stream itself is counted.

## Consequences

A Go module larger than Go itself allows cannot be stored, and a `checked` `.tar.xz` over roughly 400 MiB unpacked is refused for its decompressor memory before it reaches the byte limit. A future plugin whose `checked` archives are legitimately larger needs a new record to raise the budget.

## Links

- `apps/sindri/src/engine/archive.zig`, `apps/sindri/src/engine/plugin_store.zig`
