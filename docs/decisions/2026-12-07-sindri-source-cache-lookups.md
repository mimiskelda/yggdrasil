# Sindri's source stat cache: fewer map lookups, no repacked entries

- Status: Accepted
- Date: 2026-12-07

## Context

hoddmimir issue 678 (audit item 2.9) proposed three changes to `apps/sindri/src/cas/source_cache.zig`: reorder `StatKey` and `Entry` to drop 16 to 24 bytes of padding per entry (128 to 112 bytes, or 72 with `i64` timestamps), collapse the five `StringHashMap` lookups in `SourceCache.ingest` to two, and drop the one map lookup per entry in `serialize`. Each was measured before it was acted on, with a standalone ReleaseFast benchmark on an Apple Silicon Mac that runs the old and the new file side by side on 20,000 small source files (warm cache, no file hashed).

## Decision

- **Collapse the lookups in `ingest`.** The memo map is probed once with `getOrPut` (and the slot removed again if the stat or the hash fails, so a failure is not memoized), and the stat cache once with `getEntry`, whose key and value pointers serve the reuse check, the in-place update and the owned key. A warm hit goes from four lookups (`ingested.get`, `entries.get`, `entries.getKey`, `ingested.put`) to two, and a changed entry from five to two; a new path still needs a `put`. The map work on the hit path went from 88 to 70 ns per file (median of 31 runs, twice). The whole warm `ingest` costs 5 to 7 µs per file, almost all of it the two `stat` calls (the source and its blob), so the gain is below the run-to-run noise end to end. It is kept because it costs about a dozen lines in `ingest` and no new state: the memo slot is filled with the arena-owned path before `ingest` returns, so the caller's `rel_path` is never kept.
- **Sort the map's entries, not its keys, in `serialize`.** Each row already carries its value pointer, so the `get` per entry is gone. Writing 20,000 entries went from 11.4 to 10.4 ms, 12.5 to 10.8 ms and 14.2 to 12.1 ms in three alternating rounds; formatting the lines is the rest. `serialize` runs only when the cache changed.
- **Leave `StatKey` and `Entry` as they are.** Zig lays out a non-`extern` struct itself and already orders the fields by alignment: `@sizeOf(Entry)` is 112 bytes and `@sizeOf(StatKey)` 48 today, so reordering the declarations changes nothing. The remaining 8 bytes of padding come from the 16-byte alignment of `i96`.

## Alternatives rejected

- **`i64` timestamps (80-byte entries).** `std.Io` reports times as `i96` nanoseconds and the cache file stores them as such; narrowing them changes which files parse and how a far-future or far-past time compares, which this issue rules out. It would save 32 bytes per entry, about 1 MB at 20,000 files with the map's spare capacity, against peak RSS in the tens of megabytes.
- **An `extern` or `packed` struct.** No smaller than the compiler's own layout, and it fixes an order by hand.

## Consequences

- No behaviour, cache key or file format changes; the existing `source_cache.zig` tests cover the paths, and new ones check that a failed stat is not memoized, that the memo keeps its own copy of the path, and that a cached entry for a file that is racy again is dropped.

## Links

- hoddmimir issue 678
