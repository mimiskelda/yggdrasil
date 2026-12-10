# `sindri-out/` keeps an output that already holds the built digest

- Status: Accepted
- Date: 2026-12-09

## Context

Issue HM-205 (review section 1.6) found that `buildTarget` (`apps/sindri/src/engine/pipeline.zig`) rewrote every root output into `sindri-out/` on every build, even when the file there already held the built bytes: a temp file, a copy from the CAS and a rename on the local path, and a fresh download on the remote one. On macOS the copy is a `clonefile`, and a warm `./sindri build //apps/sindri` spent 0.64 ms materializing its three plugin modules. On Linux it is a full data copy. A 20 MB copy and rename took about 40 ms in a Linux container, so the cost grows with output size on every warm build.

## Decision

Before materializing a root output, Sindri checks the file already in `sindri-out/`. It keeps the file when the file is a regular file, has the right size and executable bit, and either:

- has a stat entry that is not racy, whose stat (size, mtime, ctime, inode) matches the file and whose digest is the built one, or
- hashes to the built digest.

A file it keeps by hashing whose stat is old enough (by the source stat cache's racy margin) gets an entry, so the next build keeps it with one `stat`. Every other file is rewritten as before, and its entry is dropped. The entries live in `.sindri/cache/out-stat`, in the source stat cache's format and with its rules ([0190](0190-sindri-cas-key-ingest-and-decoder-details.md), item 5). The decision itself is a pure function (`out_stat.check`), which the I/O shell calls.

The same warm build now spends 0.05 ms materializing on macOS. An output written by the previous build is hashed once by the first build that runs at least two seconds after it was written. After that it costs one `stat` per build.

## Alternatives rejected

- Recording an entry right after writing the file: the file's mtime and ctime are then within the racy margin. An in-place edit in the same timestamp tick would keep the stat, and the edit would go unnoticed.
- Always comparing by hash: it reads every output on every build. On Linux that is about as costly as the copy it saves.
- Reflinking on Linux (`FICLONE`) as well: it helps only on filesystems that support it (btrfs, XFS), not ext4, and still writes and renames a file per output per build.

## Consequences

A user's edit to a file in `sindri-out/` changes its ctime, so the next build sees the edit and restores the built bytes. A file whose mode was changed keeps its content and mode as long as the executable bit still matches. An entry for an output that is no longer built stays until its file is gone.

## Links

- Issue HM-205.
- `apps/sindri/src/engine/out_stat.zig`, `apps/sindri/src/engine/pipeline.zig` (`buildTarget`).
