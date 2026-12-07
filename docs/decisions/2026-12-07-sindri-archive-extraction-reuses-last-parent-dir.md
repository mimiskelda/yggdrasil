# Archive extraction reuses the last parent directory; hardlinked inputs are made read-only with one `fchmodat`

- Status: Accepted
- Date: 2026-12-07

## Context

hoddmimir issue 680 (Sindri audit 2.15) found that archive extraction (`apps/sindri/src/engine/archive.zig`) walked every entry's parent path from the extraction root, one `mkdirat`, `openat` (no-follow) and `close` per component, and that `writeMaterialized` (`engine/executor.zig`) made each hardlinked input read-only with `open`, `fchmod` and `close`. Extracting 3,840 files six directories deep made about 79,000 of those calls on Linux (`strace -c`), about 20 per file.

## Decision

- The extraction sink keeps one open handle: the last parent directory it reached, with its path. An entry whose parent is that path uses the handle; one whose parent lies below it walks only the remaining components from it; any other walks from the root. Each walk still creates and opens every component without following links, so an entry through a symlink is still refused. The handle stays valid because extraction only ever adds names: a directory reached by a path is never removed, renamed or replaced by a later entry (directories and symlinks fail on an existing name). The sink closes it when extraction ends.
- A hardlinked input is made read-only with `fchmodat` on its path in the sandbox, one call instead of three, with the same link-following and the same ignored error.

Measured on the same machine, before against after: extracting the Node v22.12.0 darwin-arm64 tarball (6,061 entries) went from 1,866 ms to 1,021 ms median on macOS; a synthetic 3,840-file archive from 509 ms to 196 ms (macOS) and from 56 ms to 35 ms (Linux, in a container), with `openat` 27,700 → 4,600, `mkdirat` 23,600 → 580 and `close` 27,700 → 4,600 per extraction. `fchmodat` saved about 0.5 µs of the roughly 11 µs a hardlinked input costs on Linux; on macOS it was within noise. The repository benchmark has no scenario that extracts an archive and showed no change.

## Alternatives rejected

- Keeping every directory of the current path open (a stack, so moving sideways reopens only the differing tail): it holds one descriptor per path component, so a deep archive could reach the process's descriptor limit (256 by default on macOS), where today extraction holds at most two. Tar and zip list a directory's files together, so one cached parent catches nearly all of the gain.
- Storing CAS blobs read-only when they are written, so hardlinked inputs need no `chmod`: blobs already in a store were written `0o644`, so the link would still need a mode check (one call, as `fchmodat` is) unless the store were migrated; the remaining saving is under 5% of linking an input.
- Reusing one gzip window buffer per worker (also proposed in the audit): it saves one 64 KiB allocation per archive, unmeasurable next to extracting it.

## Consequences

Extraction holds one more open descriptor (the cached parent) for its duration. A test extracts entries whose parents come in every order (same, below, above, sideways, prefix-sharing sibling) and refuses an entry through a symlink created below the cached parent.

## Links

- hoddmimir issue 680; hoddmimir issue 671 (the audit).
- `apps/sindri/src/engine/archive.zig` (`Sink.openDirNoFollow`), `apps/sindri/src/engine/executor.zig` (`writeMaterialized`).
