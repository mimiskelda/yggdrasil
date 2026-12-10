# Toolchain-level exclude and pin placeholders

- Status: Accepted
- Date: 2026-12-09

## Context

The `rust` toolchain in `WORKSPACE.kdl` lists 26 archives across four platforms, and every one carried the same `{ exclude "manifest.in" }` block, because `exclude` was only accepted on an `archive`. Separately, `sindri pin` told a user with no `rules` block to add `rules { http_archive url="..." sha256="..." }`, but it validated `WORKSPACE.kdl` before pinning, and the workspace parser rejects any `sha256` that is not 64 lowercase hex digits, so the block it asked for could never be pinned.

## Decision

- An `exclude` node directly under a `toolchain` applies to every archive of every platform, after the archive's own globs. The parser appends it to each archive's exclude list, so the toolchain digest is computed exactly as before: moving a glob from every archive to the toolchain keeps the same key and needs no new download.
- `sindri pin` validates the workspace with the url and sha256 it is about to replace swapped for well-formed stand-ins, so the target block may hold any placeholder strings. Every other part of the workspace is still validated, and a build still rejects a placeholder.

## Alternatives rejected

- Shared `archive` nodes at the toolchain level (the cross-target `rust-std` archives repeat on all four platforms): it changes archive order and so every rust toolchain key, and raises questions about the single-`url` platform form. Left for a separate change.
- Letting the workspace parser accept an unpinned `sha256` everywhere: a build would then have to fail later, on download, instead of at load.

## Consequences

`WORKSPACE.kdl` states the rust `manifest.in` exclude once. A new rules archive or plugin can be added with placeholder values and filled by `sindri pin`; only one placeholder can be filled at a time, since the others still fail validation.

## Links

- `apps/sindri/src/loader/workspace.zig`, `apps/sindri/src/engine/pin.zig`, `apps/sindri/README.md` ("Toolchains", "Pin")
