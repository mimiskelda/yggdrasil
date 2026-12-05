# 0203. Sindri package store, rules source and sync details: names that become paths, npm platform lists, lockfile pins, lock-free readiness, uncached rules failures, rewrite placement and sync rewrites before writes

- Status: Accepted
- Date: 2026-12-04

## Context

The code comments of `apps/sindri/src/engine/` `bun_lock.zig`, `bun_store.zig`, `cargo_lock.zig`, `cargo_store.zig`, `package_store.zig`, `rules_source.zig`, `rule_decls.zig`, `sync.zig` and `sync_runner.zig` recorded several choices that neither `apps/sindri/README.md` ("Rules", "Bun packages", "Cargo crates", "Sync") nor an earlier record ([0021](0021-bun-offline-package-store.md), [0034](0034-sindri-sync-resolvers.md), [0059](0059-sindri-sync-manages-srcs.md), [0079](0079-sindri-sync-skips-git-ignored-files.md), [0083](0083-rust-in-sindri.md), [0087](0087-cargo-crates-no-index.md), [0148](0148-sindri-rules-from-a-pinned-archive.md)) states. Decision [0160](0160-no-code-comments.md) removes code comments, so they are written down here.

## Decision

1. **Names and versions become paths.** A Bun package name is `name` or `@scope/name` and nothing else, with no other separator and no dot segment, because the cache folder name built from it becomes a path in the store. A crate name is ASCII alphanumerics, `-` and `_`, and a crate version is alphanumerics, `.`, `-` and `+`, so `<name>-<version>` has no path separator.
2. **npm platform lists.** For one `os` or `cpu` list: an empty list matches; an entry `!<cur>` excludes; otherwise a list with positive entries must name the current value, so `none` never matches.
3. **Only what the lockfile pins.** A `Cargo.lock` entry with a git source, another registry, or a crates.io entry without a checksum is an error naming the crate, because Sindri can only pin what the lockfile pins.
4. **The lockfile may not change during a build.** At install time the lockfile is read again and must still hash to the sha256 the store digest was computed from, since the action keys were computed from that content. Otherwise the install fails with "changed during the build; run it again".
5. **Readiness without the lock.** A reader, in this process or another one sharing the store, checks a store's readiness (its `.extracted` marker) without taking the install lock, so a sealed store is read-only before it can be seen as ready. Parallel fetches start no new job after the first failure; each job keeps its own error.
6. **Rules source resolution.** A failure to resolve the rules root (fetch or extraction of a pinned archive) is not cached, so a later call in the same process reports it again. Reading the rules updates the extracted tree's access time, which is how `sindri cache gc` sees that it is in use.
7. **Rule declarations of missing rules.** Looking up the built-in behaviour a rule declares gives none, instead of an error, when the rule's source is missing or invalid: selection uses it only to keep wildcards off publish and serve targets, and such a rule fails its evaluation before anything runs. Whether a rule declares a marker is false in that case, since such a rule fails its evaluation before anything runs.
8. **Where `sync` adds.** New deps go after the last kept dep, else into the first `deps` node that stays anyway (it has a `select` block or properties), else into the first `deps` node. A kept pattern of a `glob` node with `exclude`s is not used as the place for a new pattern, since beside it the new pattern would inherit those excludes. When a block that gets new children has no kept child and holds comments, slashdashed nodes or removed children, the new children go on lines before its `}`.
9. **Rewrites before writes, a line at a time.** `sync` computes every rewrite before printing or writing anything, so a failure while computing any package's rewrite leaves every `BUILD.kdl` as it was; a failure while printing or writing can still leave the files written before it changed. It prints and flushes its report one line at a time, because the progress tree may be drawn between two flushes.

## Alternatives rejected

- None recorded (rationale not recorded).

## Consequences

- The `Cargo.lock` reader covers only the TOML subset Cargo writes; #996 tracks replacing it with a full TOML parser.
- A lockfile edit during a build fails the build instead of producing a store that does not match its key.

## Links

- #892 (part of #882), #996
- `apps/sindri/src/engine/bun_lock.zig`, `bun_store.zig`, `cargo_lock.zig`, `cargo_store.zig`, `package_store.zig`, `rules_source.zig`, `rule_decls.zig`, `sync.zig`, `sync_runner.zig`
