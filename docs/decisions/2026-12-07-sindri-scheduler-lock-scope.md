# Sindri scheduler and toolchain locks cover shared state only

- Status: Accepted
- Date: 2026-12-07

## Context

The owner's Sindri performance audit (hoddmimir issues 671 and 672) found three locks held over work that does not need them. Each scheduler worker built its action's input Merkle tree (depset flattening, de-duplication, sorting, SHA-256) while holding the scheduler's one mutex, and wrote action output to stderr under it. `toolchains.Set` held one mutex across whole toolchain downloads, extractions and tree ingests, so installing one toolchain blocked every worker that needed another, already installed one. The graph loader's mutex was only ever taken on the main thread.

## Decision

- A worker flattens its input depset outside the lock, copies only the artifacts' path, digest and executable bit under it (`ArtifactRegistry.treeEntries`), and builds the Merkle tree after releasing it. The path de-duplication pass is dropped: the registry gives a path one id and `flatten` returns each id once, which a test holds.
- Action output is written under a separate output mutex, taken before the scheduler mutex and only when there is output. The worker checks under the scheduler mutex that no fail-fast error was recorded first.
- `toolchains.Set` has one mutex per toolchain. Concurrent installs of different toolchains were already safe: each has its own destination and install `flock`, shared CAS blobs and caches are written to unique temporary names and renamed, and the arena allocator is thread-safe.
- `SharedLoader` loses its mutex.

Measured on the 3,000-target benchmark fixture (darwin-arm64, 8 CPUs): time workers spend waiting for the scheduler mutex fell from about 26 ms to 3 ms per no-op build and from about 24 ms to 3 ms per one-source rebuild; time it is held fell from 7 to 12 ms to under 1 ms. The paired benchmark moved `warm-noop-build` by −3.6% and `rebuild-one-source` by −2.3%.

## Alternatives rejected

- An atomic "installed" fast path in front of the per-toolchain mutex: an uncontended mutex costs as much as the atomic it would skip, so it adds a second protocol for no measurable gain.
- Persisting failure logs outside the lock: they are written once per failed action, and the fail-fast path writes into the shared diagnostic, so moving them buys nothing measurable and complicates the error path.
- Writing action output with no lock held at all: blocks from two actions would interleave.

## Consequences

A fail-fast build can print the output of an action that finished in the same instant as the failing one; before, whichever took the scheduler mutex first decided that. Cold installs of different toolchains now run in parallel, which can open more downloads at once.

## Links

- hoddmimir issues 671 and 672.
- `apps/sindri/src/engine/scheduler.zig`, `toolchains.zig`, `graph.zig`.
