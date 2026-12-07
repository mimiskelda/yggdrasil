# Sindri hashes a blob once where it already knows the digest, and keeps the HashMap Merkle builder

- Status: Accepted
- Date: 2026-12-07

## Context

The owner's Sindri performance audit (hoddmimir issue 675, audit items 2.6 and 2.13) proposed a sort-and-sweep Merkle builder and the removal of repeated SHA-256 passes and disk re-reads. The findings were unverified; each was measured before it was changed (ReleaseFast, darwin-arm64). It builds on [2026-12-07-sindri-scheduler-lock-scope](2026-12-07-sindri-scheduler-lock-scope.md), which moved Merkle building out from under the scheduler mutex.

## Decision

- `LocalCas.putBytesWithDigest` stores bytes whose digest the caller already has. `BuiltTree.storeInto` uses it for the directory blobs the builder has just hashed: about 1.5 µs to 1.0 µs per already-stored 1 KiB blob.
- `CacheClient.batchReadIntoCas` verifies each downloaded blob once and stores it with that digest (it hashed it twice: up to about 2.6 ms per 4 MiB batch), and checks the CAS at the end only for requested digests the response did not carry (up to 500 `fstatat` calls, about 3 ms, per batch).
- `Fetcher` hashes a download while it streams to the temporary file, instead of reading the file back, and computes SHA-256 once when the pin is SHA-256 (Cargo). `fetchPinned` returns the open, verified file, which `cargo_store`, `bun_store` and `plugin_store` unpack on a fresh download instead of hashing the CAS blob again. The verified download is renamed over any blob already stored under its digest, so a same-size corrupted blob that failed the check is repaired (before, a Bun install kept it and failed). A blob already in the store is still checked before unpacking, and `externals` keeps its documented check before extracting. 8 MiB download and pre-extraction check: Cargo 13–21 ms to 6–9 ms, Bun 36–41 ms to 20–25 ms.
- `EvalPack` keeps the hash `lookup` verified, and hashes an added output once in `add`, so `encode` no longer hashes every used entry on save. A 42 MB pack of 17,507 entries: encode 37–46 ms to 17–28 ms, with identical bytes.

Digests, CAS keys and the eval pack format are unchanged.

## Alternatives rejected

- **Sort-and-sweep `merkle.buildTree`** (one sort of every path, then a linear pass with a depth stack). Implemented, and checked against the current builder on 20,000 random inputs (byte-identical blobs). It was slower at every size: 10 entries 1.6 to 2.1 µs, 500 entries 78 to 148 µs, 5,000 entries 1.15 to 2.0 ms, 50,000 entries 19 to 25 ms. Sorting whole paths compares long shared prefixes O(n log n) times, while the HashMap builder hashes each segment once and sorts only within a directory.
- **Pre-sizing `serializeDirectoryNode`** to its exact length, with a fixed writer or direct slice writes: within noise of the `ArrayList` version.
- **Reading a new large file once in `LocalCas.putFile`** (stream to a temporary file while hashing). 35–40% faster for a new blob, but 1.5 to 2.5 times slower when the blob is already stored, which is the common case (re-ingesting unchanged files), because it writes the whole file every time. Reusing the first 64 KiB chunk in the hash pass saved less than the noise and was dropped as well.
- **A hash set in place of `batchReadIntoCas`'s linear digest lookup**: 500 entries at most, about 50 µs per batch against a network round trip.

## Consequences

A Bun tarball, crate or plugin archive fetched in the same install is unpacked from the bytes that were hashed as they arrived; disk corruption between that write and the read is no longer caught in that call, but on any later use of the cached blob.

## Links

- hoddmimir issue 675.
- `apps/sindri/src/cas/local_cas.zig`, `merkle.zig`, `fetch.zig`, `src/engine/cargo_store.zig`, `bun_store.zig`, `plugin_store.zig`, `src/remote/cache_client.zig`, `src/roc_host/eval_pack.zig`.
