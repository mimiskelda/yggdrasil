# 0087. The Cargo crate store finds crates in the CAS by their lockfile checksum, with no index of its own

- Status: Accepted
- Date: 2026-11-30

## Context

[0083](0083-rust-in-sindri.md) (decision 4) has the `cargo_crates` store keep "an index under `.sindri/cache/cargo-crates/` as for Bun". The Bun store needs its index because `bun.lock` pins each tarball by sha512, while `LocalCas` names blobs by sha256: `.sindri/cache/bun-packages/<sha512>` maps one to the other ([0021](0021-bun-offline-package-store.md)). A `Cargo.lock` `checksum` is the sha256 of the `.crate` file, which is already the CAS key (#427).

## Decision

- The store looks each crate up in `LocalCas` by its `checksum` directly and downloads it only when the blob is missing. There is no `.sindri/cache/cargo-crates/` index. A lockfile change still fetches only the new crates.
- The rest of 0083's decision 4 stands: the checksum is checked before a download enters the CAS and again before extraction (a blob that fails the second check is dropped and downloaded again).
- The Bun and Cargo stores share their fetch, verify, parallel fetch and temp-dir-and-rename code (`apps/sindri/src/engine/package_store.zig`).

## Alternatives rejected

- **An index as for Bun:** it would map a sha256 to the same sha256, a second file per crate that can only go stale.

## Consequences

- Removing a crate's blob from the CAS (a cache cleanup) makes the next install download it again, as for any toolchain archive.
- Until the root Cargo workspace exists (#434), the only declared store is `sindri_cargo_fixture`, for Sindri's test crate in `apps/sindri/testdata/cargo-crates`. Its `cargo_crates "cargo_crates" lockfile="Cargo.lock"` comes with that workspace.

## Links

- #427, #424; [0083](0083-rust-in-sindri.md), [0021](0021-bun-offline-package-store.md).
- [`apps/sindri/README.md`](../../apps/sindri/README.md), "Cargo crates".
