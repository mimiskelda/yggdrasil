# Checked archives unpack within a budget

- Status: Accepted
- Date: 2026-12-09

## Context

A plugin store archive pinned by `checked` is unpacked before the plugin verifies it ([`2026-12-09-go-modules-from-a-plugin-store`](2026-12-09-go-modules-from-a-plugin-store.md)), so the bytes Sindri decompresses are whatever the registry served. Archives pinned by `sha256` or `integrity` are hashed before they are unpacked, so their content is what the lock file names. Extraction had no limit on the bytes or entries it writes, and accepted a zstd window of up to 1 GiB.

## Decision

`archive.extractWith` takes `Limits`: the bytes its regular files may hold in all, the entries it may read and the largest zstd window it allocates. Each file entry's declared size (the tar header size or the zip uncompressed size, which the decompressor streams exactly) is charged before the file is created, and every entry counts, skipped ones included. A `checked` archive unpacks with `archive.unverified_limits`: 500 MiB, the uncompressed limit Go's own module zips have (`golang.org/x/mod/zip`, `MaxZipFile`), 2^18 entries, and a 128 MiB zstd window, the largest the zstd CLI decodes without `--long`. Going over fails the install with a diagnostic that names the archive, the entry and the limits. Hash-pinned archives keep no byte or entry limit and the 1 GiB window.

## Alternatives rejected

- One limit for every archive: toolchain archives pinned by hash run to several GiB unpacked, and their content is already fixed by the lock file, so a limit there would break real toolchains without stopping an attacker.
- Counting the bytes written through a wrapping writer: tar and zip stream exactly the declared size, so checking it up front refuses the entry before any byte of it reaches the disk, with no extra copy.

## Consequences

A Go module larger than Go itself allows cannot be stored. A future plugin whose `checked` archives are legitimately larger needs a new record to raise the budget.

## Links

- `apps/sindri/src/engine/archive.zig`, `apps/sindri/src/engine/plugin_store.zig`
