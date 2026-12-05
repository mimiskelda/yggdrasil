# 0206. Sindri archive, externals and toolchain install details: kernel-checked parents, capped zstd windows, the xz adapter, read-only publishing, one readiness check, permission syscalls, the toolchain key encodings and the store's last-use times

- Status: Accepted
- Date: 2026-12-04

## Context

The comments in Sindri's archive extraction, external tools and toolchain files (`apps/sindri/src/engine/archive.zig`, `externals.zig`, `toolchains.zig`) were removed under [0160](0160-no-code-comments.md) (#889). Most of what they said is already in `apps/sindri/README.md` ("External tools", "Toolchains", "Bun packages", "Cargo crates", "The store"), [0102](0102-fixed-toolchain-mount-path.md), [0112](0112-sindri-shared-local-store.md), [0146](0146-sindri-remote-toolchain-launcher.md), [0148](0148-sindri-rules-from-a-pinned-archive.md) and [0159](0159-sindri-execution-platforms.md). This record keeps the details that were written nowhere else.

## Decision

- **The kernel decides whether a parent is a symlink.** Extraction opens each parent component of an entry with `O_NOFOLLOW` instead of comparing strings, so an entry below an in-archive symlink (or below a non-directory) is refused by the kernel, and case-insensitive file systems are covered too.
- **zstd windows are capped.** The largest window accepted is `1 << 30` bytes (`zstd --long=30`); a frame that needs more is refused with `error.ArchiveWindowTooLarge`, never allocated.
- **tar.xz goes through a streaming adapter.** The standard library's xz decoder panics on `discard`, which the tar iterator uses to skip block padding, so the tar reader reads the xz stream through an adapter that only forwards `stream` and discards by streaming into a discarding writer.
- **Externals resolve before fetching.** `ensureRequested` resolves every requested name first, so an unknown name fails before any network I/O.
- **The CAS blob is re-hashed through the handle that is extracted from.** A cache hit only checks that the blob exists, so the bytes are verified through the same open file that extraction then reads; extraction never runs on unverified bytes.
- **A read-only tree is published in three steps.** Everything but the tree's top directory and its marker is made read-only in the temp directory; the temp directory is renamed into place; then the top directory and, last, the marker are made read-only. macOS 15 (the CI runners' version) refuses to rename a directory without write permission on it, even within one parent; macOS 27 and Linux do not. A read-only marker is what makes the tree ready, so no reader uses a tree while it is writable, and an install stopped in between leaves it unsealed for the next installer to finish under the install lock.
- **One readiness check.** Whether an installed tree is ready is checked once, on every command's warm path, by opening, `fstat`ing and reading the marker: as many syscalls as reading it to EOF.
- **Permission changes use real descriptors.** Clearing write bits walks directories opened with `iterate`, because on Linux a plain open is `O_PATH`, which `fchmod` rejects. Files are changed with `fchmodat` following links, which is safe because symlinks are skipped, and Linux `fchmodat` rejects `AT_SYMLINK_NOFOLLOW`. Deleting a read-only tree restores write permission on each directory before opening it, so a directory left without read or search permission is entered too.
- **Two toolchain key encodings.** A platform with several archives, or with `exclude` globs, uses the domain `sindri-toolchain-multi-v1`; a single archive without excludes keeps the `sindri-toolchain-v1` encoding, so existing action keys stay valid.
- **No empty `PATH` component.** `applyEnv` leaves `PATH` unchanged when the requested toolchains add no dirs, because an empty `PATH` component means the current directory.
- **Using a toolchain updates its times.** `sindri cache gc` evicts by last use, and reading a tree does not update its times, so the first `ensure` of a toolchain in a process sets the installed tree's timestamps (best effort; a failure is ignored).
- **The `.tree` cache file is renamed into place,** because another process sharing the store may be reading it.

## Alternatives rejected

- Comparing entry paths against recorded symlink names, instead of `O_NOFOLLOW`: it misses case-insensitive file systems.
- Rationale not recorded for the others.

## Consequences

- Symlinks in a toolchain are refused when its tree is ingested for remote execution, because the Merkle tree has no symlink nodes; #992 tracks carrying them.

## Links

- #889, #882, [0160](0160-no-code-comments.md)
- `apps/sindri/src/engine/archive.zig`, `externals.zig`, `toolchains.zig`
