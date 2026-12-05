# 0214. `rust_deps` runs one Cargo invocation per target triple

- Status: Accepted
- Date: 2026-12-04

## Context

[0144](0144-prebuilt-cargo-dependencies.md) builds the release dependency archive (`//:cargo-deps-release`) for every listed triple "in one Cargo invocation" (`--target <host> --target x86_64-unknown-linux-gnu --target aarch64-unknown-linux-gnu`). Cargo resolves features once per invocation, across every requested target. A dependency that only one target pulls in therefore changes the features of a shared crate for all of them: Brokkr's control-plane client (#1011, Brokkr #478) depends on `security-framework` on darwin only, which turns on `bitflags`' `std` feature, and the one-invocation build then compiled `bitflags` with `std` for both Linux triples as well. A crate's own action builds one triple, resolves `bitflags` without `std`, gets a different metadata hash, and finds no matching unit in the archive: `bitflags`, `openssl`, `native-tls`, `tungstenite` and the `spacetimedb-*` crates were rebuilt in every Linux action, and `fresh_deps` failed `:linux-x64` and `:linux-arm64`.

## Decision

- **The deps action runs Cargo once per triple and member manifest** (`deps_lines` in `libs/roc/build-rules/platform/Rust.roc`), each with a single `--target`, so each triple resolves features exactly as the crate action for that triple does. The triples run one after another in the one action and one target directory; the archive layout, the path rewriting and `unpack_deps_lines` are unchanged, because each invocation writes the same `<triple>/<profile>/` tree the combined one did.
- **Host units are still shared.** Build scripts and proc macros land in the host directory and a later invocation reuses them when their features match; when a triple's features differ, both versions stay in the archive, which is what the crate actions need.
- **The proof is a feature split in a fixture:** `libs/roc/build-rules/testdata/rust-member-fixture` depends on `memchr` without default features, and on darwin (`cfg(target_vendor = "apple")`) with `std`. `memchr` was already in `Cargo.lock`, so the crate store does not grow. With one invocation, the fixture's `:member-fixture-linux-x64` and `:member-fixture-linux-arm64` failed `fresh_deps` on `memchr@2.8.3`; with one per triple, they and the host targets pass.

## Measurements

`./sindri build //:cargo-deps-release`, darwin arm64, three triples, the deps action re-run by a throwaway change to the root `Cargo.toml`, alternating the two rules:

| Rule | Wall (s) | User CPU (s) |
| --- | --- | --- |
| One invocation | 23.6, 18.1, 20.4 | 28.0, 28.6, 28.1 |
| One per triple | 21.4, 20.1, 20.4 | 25.3, 25.0, 23.8 |

Wall time is level; the archive keeps 328 files and about 20.3 MB.

## Alternatives rejected

- **An archive (or target) per triple:** 0144 already rejected it; host actions do not know the host's triple at analysis and would take every archive anyway.
- **Parallel invocations per triple:** they share the target directory, and Cargo's lock on it serializes them; separate target directories would build the host units once per triple and need merging.
- **Building the crate actions for every triple too, so they unify the same way:** each action would compile every triple's dependencies to build one.
- **Working around it in Brokkr** (declaring the feature for every target): every crate with a target-only dependency would have to know about it, and `fresh_deps` would keep failing for the next one.

## Consequences

- Crates need no `BUILD.kdl` change: the `//:cargo-deps-release` archive now holds what each triple's own action resolves.
- The deps action starts Cargo once more per extra triple and manifest; with three triples and five manifests that is fifteen invocations, most of them no-ops past the first manifest of each triple.

## Links

- #1011, Brokkr #478
- [0144](0144-prebuilt-cargo-dependencies.md), [0196](0196-rust-workspace-members-per-action.md)
