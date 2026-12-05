# 0190. Sindri CAS details: stable action keys, git_repo pinning, two-pass ingest and bounded decoders

- Status: Accepted
- Date: 2026-12-04

## Context

The code comments of `apps/sindri/src/cas/` recorded several choices that neither `apps/sindri/README.md` nor an earlier record ([0112](0112-sindri-shared-local-store.md), [0127](0127-sindri-fetch-stall-limits.md)) states. Decision [0160](0160-no-code-comments.md) removes code comments, so they are written down here.

## Decision

1. **Action keys** (`action_cache.computeActionDigest` and `computeActionDigestWithToolchains`, which takes one toolchain digest per requested toolchain). They sort its own copies of `env` (by key), the declared outputs and the platform properties (by key), so the order a caller passes them in cannot change the key; `argv` stays order-sensitive. The requested toolchains' digests are hashed after everything else, in request order (which is the `PATH` order, so a different order is a different action), and only when the action requests at least one toolchain, so `computeActionDigest` and the keys of actions without toolchains stayed what they were before toolchains existed.
2. **`git_repo` pinning** (`fetch.fetchGitRepo`). A `git_repo` is pinned by `tree_sha256`, the Merkle root of the checked-out tree without `.git/`. On a CAS hit no git command runs. On a miss the repository is checked out in a temp directory, its root is computed without writing to the CAS, and only after it matches are the files and directory nodes stored; a mismatch leaves the CAS untouched. The checkout initialises a repository, fetches `rev` with `--depth 1`, and falls back to a full fetch for servers and local repositories that refuse to serve a commit by SHA.
3. **Two-pass ingest** (`LocalCas.putFile`). A file of at most 64 KiB (`small_file_limit`) is read into memory once, hashed, and on a miss written from the same bytes. A larger file is hashed by streaming and, on a miss, streamed again into a temp file; if the second pass gives a different digest the file changed underneath and the ingest fails with `error.FileChangedDuringIngest`. A blob whose digest the caller computed while writing an unlinked spool file no one else can change (`putOpenFile`) is copied without hashing again.
4. **Bounded decoders.** The decoders of `DirectoryNode` (`merkle.zig`), `ActionResult` (`action_cache.zig`) and the source stat cache (`source_cache.zig`) bound every count they read by the bytes left (for the stat cache: every entry line is longer than a hex hash), so a corrupt count cannot ask for a huge allocation.
5. **Source stat cache details** (`source_cache.zig`). A cache entry this run could not use (recorded in the future after the clock moved backwards, or racy when it was recorded) is rewritten even when its digest is right, or the file would be rehashed on every run. An entry whose digest size disagrees with the stat'ed size (the file changed after the stat) is never kept. `recorded_ns` is read from the file and may be any value, so the racy-margin arithmetic saturates. A path containing a newline cannot be written in the line format; it is left out of the cache and hashed on every run. `SourceCache` is not thread-safe: analysis ingests sources from one thread.
6. **`gc` and `.tree` files** (`store_dir.gc`). A toolchain's `<digest>.tree` file is trusted when its root blob exists, but `gc` may just have deleted the root's descendants, so when `gc` deletes a blob it also deletes every remaining `.tree` file; they are recomputed on use.

## Alternatives rejected

- Hashing an empty toolchain section for every action: rationale not recorded beyond keeping existing keys stable.
- Trusting a large file's first-pass digest on a miss: rationale not recorded beyond detecting a file that changes during ingest.

## Consequences

- Reordering `env`, outputs or platform properties in a rule never re-runs an action; reordering toolchains does.
- A large file whose two passes on a miss give different digests fails the build instead of storing content under the wrong digest. Other edits during ingest (a small file after its one read, a large file on a CAS hit) are not detected.
- After a `gc` that deleted a blob, the first use of each toolchain recomputes its `.tree` file.

## Links

- Issue #904 (comment removal in `apps/sindri/src/cas/`), epic #882.
- `apps/sindri/src/cas/action_cache.zig`, `fetch.zig`, `local_cas.zig`, `merkle.zig`, `source_cache.zig`, `store_dir.zig`.
