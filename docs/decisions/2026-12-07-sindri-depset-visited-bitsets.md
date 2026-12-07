# Bitsets for Sindri's depset traversal; flat pools and u32 handles dropped

- Status: Accepted
- Date: 2026-12-07

## Context

Hoddmimir issue 674 (item 2.5 of the owner's performance audit of `apps/sindri`) proposed three changes to `DepsetStore` (`apps/sindri/src/depset/depset.zig`): replace the hash sets `flatten` uses to remember visited depsets and artifacts with dense bitsets; replace the `u64` ids and the two arena slices per node with `u32` ids and two flat pools addressed by `{ start, len }`; and pack the postorder frame's `expanded` flag into the top bit of its id. The proposals were unverified.

`flatten` runs for every action's inputs (scheduling, the action key's Merkle tree, remote uploads) and for every dependency depset a rule evaluation reads (`depset_files`). In a warm no-op build of the benchmark fixture (3,000 targets) it ran 9,962 times over 162,009 artifacts and took 12 ms in all (about 73 ns per artifact), measured with a temporarily instrumented binary.

Depset ids are the store's indices, and a node's children always have smaller ids. Artifact ids are `ArtifactRegistry` indices: the Wasm host rejects a rule output whose direct artifact is not in the registry before it calls `create`. Both are dense.

## Decision

`flatten` uses a `std.DynamicBitSetUnmanaged` for each visited set: `id + 1` bits for depsets, and for artifacts one bit per id below the largest artifact id the store has seen. A set whose bound is above 2^18 ids falls back to the hash set used before. Zeroing a bitset costs time in proportion to its bound, not to the size of the result. With 1,000,000 artifacts in the store, 2,000 flattens of 20-artifact depsets took 2.46 ms with a bitset against 0.86 ms with the hash set; with 10,000,000 artifacts, 19.6 ms against 0.88 ms. With the limit, both cases match the hash set: 0.86 and 0.75 ms. Output and order do not change: the same traversal visits the same nodes in the same order.

Microbenchmark of `flatten` alone (ReleaseFast, Apple M-series, best of 5; the old and new code produced identical output for every case):

| Shape | Hash sets | Bitsets | Speed-up |
|:--|--:|--:|--:|
| 2,000 nodes × 20 artifacts, fan-out 3, flatten top 500 (postorder) | 57.3 ms | 10.5 ms | 5.4× |
| 10,000 nodes × 5 artifacts, fan-out 4, flatten top 200 (postorder) | 50.7 ms | 10.5 ms | 4.8× |
| 1 node × 20,000 artifacts, flatten 100 times (postorder) | 19.2 ms | 6.1 ms | 3.1× |
| the same shapes in preorder | 18.5–58.9 ms | 5.6–9.7 ms | 3.3–6.1× |

On the benchmark fixture, a local paired run of 10 runs per side on darwin-arm64 cut the `depset_files` phase of `warm-noop-build` from 14.6 ms to 4.9 ms and the `analysis` phase from 106.9 ms to 83.2 ms. Wall time and peak RSS stayed within noise on `warm-noop-build`, `rebuild-one-source` and `rule-change-analysis`, and no counter changed.

## Alternatives rejected

- Flat `direct_pool`/`transitive_pool` slices with `u32` ids (16 bytes per node instead of 32): on top of the bitsets, they made the microbenchmark only 5–20% faster, about 0.5 ms per build on the fixture. They would also change the `u64` `ArtifactId` and `DepsetId` that the scheduler, the IR parser and the Wasm host share, or add a narrowing check to `create`. The arena already places each node's slices next to each other, so pointer chasing costs little. Dropped as complexity without a measurable gain.
- Packing `Frame.expanded` into the id's top bit: measured with the flat pools above; it is part of that 5–20% and needs `u32` ids. Dropped with them.
- Bitsets with no size limit: up to 22 times slower than the hash set for small depsets in a store with millions of artifacts (numbers above).

## Consequences

`DepsetStore` keeps the largest artifact id it has seen. `flatten` allocates a bitset per call, at most 32 KiB per set; stores past the limit keep the hash set's cost. Its public API is unchanged.

## Links

- Hoddmimir issue 674 (audit item 2.5), part of the owner's 2026-12-02 audit of `apps/sindri`.
- `apps/sindri/src/depset/depset.zig`.
