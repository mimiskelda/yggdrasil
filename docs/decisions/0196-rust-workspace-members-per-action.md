# 0196. Each Rust action keeps only the workspace `members` entries that match a crate it sees

- Status: Accepted
- Date: 2026-12-04

## Context

[0083](0083-rust-in-sindri.md), decision 5, made the root `Cargo.toml` list its `members` by glob (`libs/rust/*`) so that an action, which sees only the crates it builds, still loads the workspace. That holds only while every crate is under the one glob. Cargo 1.100 treats a member glob that matches nothing as a literal path and fails with `failed to load manifest for workspace member libs/rust/*`, and a literal member whose directory is missing fails the same way. So a second entry for a crate elsewhere (Brokkr's control-plane client at `apps/brokkr/control-plane-client`, #974) broke every Rust action: the `libs/rust` actions do not see the new crate, and its actions see no `libs/rust` crate. No single glob covers both places without also matching directories that are not crates (`apps/brokkr/control-plane`), which Cargo rejects too. `CONTRIBUTING.md` claimed an unmatched glob was fine.

## Decision

- **The checked-in `members` lists crates wherever they live,** by glob or by path, and plain `cargo` in a shell sees them all.
- **The Cargo prelude rewrites `members` in the action's copy of the root `Cargo.toml`** (`sandbox_members` in `libs/roc/build-rules/platform/Rust.roc`, after the writable lockfile): it reads the `[workspace]` `members` array, keeps each entry, as written, whose shell glob matches a directory with a `Cargo.toml` in the exec root, and writes `members = [<kept entries>]` in place of the array. Every other line of the manifest stays. Keeping the entries rather than the paths they matched leaves Cargo's own glob and `exclude` handling as it was. A `#` inside a quoted entry is part of it; after the strings, a comment.
- **`//:cargo-lock` fails on an entry that matches no crate.** It sees every member, so a dropped entry there is a stale `members` line that plain Cargo would reject; the rewrite lists the dropped entries in `.sindri-dropped-members` and the check (`Rust.all_members_present`) fails naming them.
- **Every Rust action's command changes,** so every Rust action, the `rust_deps` archives and `//:cargo-lock` included, rebuilds once.
- **The proof is a crate outside `libs/rust`:** `libs/roc/build-rules/testdata/rust-member-fixture`, a `rust_static_library` for the host, darwin arm64 and both Linux targets that depends on `libs/rust/library-fixture`, so its actions see members in both places and the `libs/rust` fixtures' actions see only one. `libs/roc/build-rules/rust.test.mjs` runs the rewrite on manifests with members in two places.
- `./sindri sync` (`libs/zig/sync-rust`) and the release-config generator already handled a member outside `libs/rust`; their tests now cover it.

## Alternatives rejected

- One glob that covers every crate's location: none exists without matching directories that are not crates.
- `members = ["**"]` with `exclude`: matches every directory with or without a manifest, and Cargo fails on those without one.
- Writing the matched paths instead of the entries: also works, but loses Cargo's glob semantics (`**`, `exclude` over a glob) for no gain.
- Rewriting in the Roc rule: rules have no I/O and do not see `Cargo.toml`'s contents; the action does.
- A Cargo `--config` override: `workspace.members` is not configurable from the command line.
- One workspace per location: two lockfiles, two crate stores, and crates in different places could not depend on each other.

## Consequences

- A crate may live anywhere the release-config generator accepts a project (`libs/rust/<name>`, or nested under `apps/**` with its own `release-please.json`); its directory gets an entry in the root `members`, then `cargo metadata` and `./sindri sync` as for any crate.
- The rewrite reads entries with the shell's glob rules, not Cargo's: `**` matches one directory level, so such an entry is dropped when it matches only deeper crates. Entries in the repository are `dir/*` or literal paths.
- Supersedes decision 5 of [0083](0083-rust-in-sindri.md) where it chose the glob as what lets a partial workspace load.

## Links

- #974, Brokkr #478.
- `libs/roc/build-rules/platform/Rust.roc`, `libs/roc/build-rules/rust.test.mjs`, `libs/roc/build-rules/testdata/rust-member-fixture`.
