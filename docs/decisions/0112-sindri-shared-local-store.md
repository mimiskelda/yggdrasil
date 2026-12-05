# 0112. One Sindri store per machine, shared by every worktree

- Status: Accepted
- Date: 2026-12-01

## Context

Sindri kept its CAS, action cache, rule caches and extracted toolchains under `<workspace>/.sindri/`. Every Regent worker starts in a fresh worktree, and a Mac has no remote cache to fall back on (CI writes the `ci` instance on Linux only). So each worker's first `bun scripts/validate.ts` rebuilt everything another worktree on the same machine had already built, while it held the machine-wide validation lock. In #515, `./sindri sync --check` took 121 s cold against 0.5 s warm, and three cached test targets took 145 s cold against 0.6 s warm. The launcher already shares its binaries across worktrees under `${XDG_CACHE_HOME:-~/.cache}/sindri/launcher/`.

A shared cache that serves a wrong result is worse than a slow one. So before sharing, every store had to be checked for three things: keys or contents that depend on the worktree's path, writes that are not safe with several writers, and formats that another Sindri version could misread. Several worktrees on different branches run different Sindri versions at the same time.

## Decision

1. **One store directory.** Sindri resolves one store directory per command (`src/cas/store_dir.zig`):
   - `$SINDRI_CACHE_DIR` when it is set and non-empty. `workspace` means `<workspace>/.sindri`, and a relative path is resolved against the workspace root.
   - `<workspace>/.sindri` in CI (`$CI` set and not `false` or `0`, or `--ci`). CI's sticky disks restore that layout ([0042](0042-sindri-sync-resolver-disk.md), [0062](0062-sindri-toolchains-on-zig-c-cache-disk.md), [0094](0094-rust-checks-and-toolchain-disk.md)), and CI runs are unaffected.
   - Otherwise `$XDG_CACHE_HOME/sindri/store/v1` (if absolute), else `~/.cache/sindri/store/v1`, next to the launcher's binaries. The `v1` names the layout: a layout change takes a new directory instead of reusing this one.
   - `<workspace>/.sindri` when neither `XDG_CACHE_HOME` nor `HOME` is set, as inside an action.
   - A run step gets `SINDRI_CACHE_DIR` set to its Sindri's store, so a Sindri it starts (a non-hermetic test that runs `./sindri build`) uses the same store. Run targets forward `HOME` and `XDG_*` but not `CI`, so without this a nested Sindri in CI picked the empty machine-wide store and built cold.
2. **What is shared.** The store holds the same layout `.sindri/` held: `cas/blobs`, `cas/ac`, `cache/{rules,modules,eval,bun-packages}` and `toolchains/` (toolchains, Bun and Cargo package stores, `<digest>.tree`). `LocalCas.store_path` is the one root every one of them derives from.
3. **What stays in the worktree.** The source stat cache (`.sindri/cache/source-stat`) is keyed on workspace-relative paths and validated by inode and ctime. Shared, it could not give a wrong digest (another worktree's files have other inodes), but it is one last-writer-wins file, so worktrees would keep overwriting each other's entries. Sandboxes (`.sindri/sandbox`), run dirs, logs, `.sindri/tools` (externals, whose relative path is part of the rule input) and `sindri-out/` stay per worktree too.
4. **Concurrent writers.** Every write into the store is a temp file or directory renamed into place:
   - CAS blobs, action cache entries, the eval pack and the Bun integrity index already were.
   - The toolchain `.tree` file was written in place; it is now written in `cas/tmp` and renamed. The rule cache's per-key index stays written in place: a reader that sees half a line gets a parse failure or a size the CAS check rejects, so a miss and never a wrong digest, and every writer of a key writes the same digest. A failed write is ignored and only costs a later miss (see the lock-file note below). Renaming each entry measured +6.6% on the benchmark's `rule-change-analysis` (2.70 s to 2.88 s locally).
   - Toolchain and package store installs re-checked the `.extracted` marker, then deleted the destination and renamed their copy into place. Between the check and the delete, another process could complete the same install, and this one would delete a tree that process was about to run from. An install now takes an exclusive lock on `toolchains/.lock-<digest>` (`flock`) around the check, the extraction and the rename. A second installer waits, finds the marker, and does not extract the archive again.
   - Temp names carry the PID and a per-process counter, so live processes never collide.
   - Lock files are opened without `O_CREAT` once they exist, and a failed create is retried: on macOS, `openat` with `O_CREAT` failed with `ENOENT` in 4 of 25 runs of the concurrent-build test while other threads created the same lock file.
5. **Several Sindri versions at once.** Every format has a magic or domain string (`SACR\x01` results, `sindri-action-v1`, `sindri-eval-v3`, `sindri-module-v1` plus the Wasmtime version and engine configuration, `sindri-toolchain-v1`, the store `layout_version`, `sindri-eval-pack-v1`). An entry from another format reads as a miss, never as data. Keys carry no Sindri version, exactly as for the remote cache, which CI shares across Sindri versions ([0084](0084-draupnir-cache-in-ci.md)): a change to what a key means must bump its domain string. That rule is not new; sharing only widens who sees a mistake.
6. **No worktree paths in keys.** Action keys hash argv, the rule-emitted environment, the input Merkle root (workspace-relative paths), the outputs and the toolchain digests; the host environment is never inherited, and the toolchain mount paths on `PATH` are added after hashing. Rule compile keys hash the rule source and the `rules_dir` contents by relative path; evaluation keys hash the Wasm and the canonical rule input, which holds only relative paths. `src/engine/shared_store_e2e_test.zig` builds the same sources in two roots at different absolute paths: the second build runs no action, compiles and evaluates no rule, and gets byte-identical outputs.
7. **Absolute paths inside cached outputs.** On macOS an action runs in `<worktree>/.sindri/sandbox/exec-<pid>-<n>` with `_toolchains/<name>` linking to the toolchain's absolute path, so outputs such as debug info can embed those paths. Sandbox paths already differed on every execution in a single worktree, so sharing adds no new kind of hit. Toolchain paths now become the same in every worktree (`<store>/toolchains/<digest>`), which lets more Zig caches hit, not fewer.
8. **Materialising.** Inputs are still hard-linked from the CAS into the sandbox (read-only, with a copy fallback), which needs the sandbox and the store on one filesystem. `~/.cache` and the worktrees are on the same APFS volume on the Macs in use. On another volume, hard links fail and Sindri copies, which is correct but slower. `sindri-out/` is still copied.
9. **Garbage collection.** Nothing is evicted automatically. Every process that opens the store holds a shared lock on `<store>/lock`. `sindri cache gc --max-size=<N>[K|M|G]` takes it exclusively (it waits for running builds), removes leftovers of interrupted runs (`cas/tmp`, `.tmp-*`, `.lock-*`), then deletes the least recently used entries (the later of atime and mtime: blobs, action cache entries, rule cache index files, whole toolchain trees) until the store fits. Every reader treats a missing blob as a miss: the action cache checks its blobs, the rule caches and `.tree` files fall back to recomputing, and the source stat cache rehashes. `sindri cache info` prints the store's size by area.
10. **Removing a worktree** (`regent branch rm`) needs no store work: the worktree's `.sindri/` holds only per-worktree state.

## Alternatives rejected

- **Opt-in only:** every worker would have to set the variable, and a forgotten one pays the cold cost the change is for. The owner chose on by default with an opt-out.
- **Link `.sindri/` or its subdirectories to a shared directory:** Sindri fails with `NotDir` when `.sindri/toolchains` is a symlink ([0062](0062-sindri-toolchains-on-zig-c-cache-disk.md)); it would also share the source stat cache, sandboxes and logs, and the install race (decision 4) would remain.
- **Share the source stat cache too:** see decision 3. It is cheap to rebuild (one hash per source file).
- **A Sindri version in every key:** every branch that changes Sindri, and every merge of one, would start cold, which is most of what workers do. The domain strings already separate incompatible formats.
- **A process-wide lock instead of per-tree install locks:** builds from different worktrees would serialise; only installs of the same tree need ordering.
- **`clonefile` (copy-on-write) instead of hard links for sandbox inputs:** it would protect the shared blob from an action that chmods and writes an input, but costs a syscall per file and is macOS-only. Writing into an input was already a corruption of the worktree's CAS before; it is left as a follow-up if it ever happens.
- **Automatic eviction now:** the owner chose to start with the manual `cache gc` and decide on automatic eviction once the growth is measured (follow-up issue).
- **`~/Library/Caches` on macOS:** one location on every OS, next to the launcher cache, is simpler to document and override.

## Consequences

- A fresh worktree's first build of targets another worktree has built is served from the store: the numbers are in the pull request.
- The store only grows, by everything every worktree builds, including toolchains (Zig is about 420 MB) and package stores. `sindri cache info` shows it; `sindri cache gc` trims it. Automatic eviction is a follow-up.
- A Sindri change that alters what a key means without bumping its domain string now poisons every worktree's store, not just one. Reviewers of Sindri changes check the domain strings, as they already must for the remote cache.
- `SINDRI_CACHE_DIR=workspace` restores the old per-worktree layout, for example to compare a cold build.
- The benchmark sets `SINDRI_CACHE_DIR=workspace`, because its cold scenarios delete `.sindri/`.

## Links

- Issues #519 and #515 ("Local worktrees").
- `apps/sindri/src/cas/store_dir.zig`, `apps/sindri/src/engine/shared_store_e2e_test.zig`.
