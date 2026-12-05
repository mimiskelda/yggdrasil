# 0042. PR CI restores the `sync` resolver module from a sticky disk written once per key

- Status: Superseded by 0110 and 0218
- Date: 2026-11-29

## Context

PR CI runs `./sindri sync --check` on every pull request ([0034](0034-sindri-sync-resolvers.md)). It first builds `//libs/zig/sync-typescript:wasm`, a genrule that runs `zig build -Doptimize=ReleaseSmall` with Sindri's hermetic Zig toolchain. Nothing kept `.sindri/` between runs, so every PR downloaded Zig and built the module from empty caches. The step took 69 s on the 4-vCPU Linux runner (PR #325). The check itself takes well under a second (#324).

Sindri's action key holds argv, env, the input Merkle tree (workspace-relative paths, content digests, exec bits), the outputs and the toolchain digest. It holds no absolute paths, mtimes or inodes. A hit needs only the `ActionResult` under `.sindri/cas/ac` and the blobs it references. On a hit, Sindri neither runs the action nor downloads its toolchain. Measured locally in two fresh clones:

- A cold `sync --check` took 69.5 s and left 53 MB in `.sindri/cas`: one action result, 26 small blobs and the 54 MB Zig archive.
- Copying the action result and the small blobs (1.3 MB) into the second clone made `sync --check` take 3.2 s.

A Debug build of the module is no faster: 71 s cold.

## Decision

The checks job in `reusable-ci.yaml` mounts a Blacksmith sticky disk at `$RUNNER_TEMP/sync-cache` through `.github/actions/sync-cache`, before the sync step. If the disk is marked complete, the action copies the disk's `cas/` into `.sindri/cas`.

The key comes from `sync-cache.mjs`, a pure function with tests. It is `sindri-sync-v1-<platform>-<digest>`. The digest covers:

- the Zig pin;
- `BUILD.kdl`, `build.zig`, `build.zig.zon` and `src/**` of `libs/zig/sync-typescript` and `libs/zig/kdl`;
- the rules the action goes through (`genrule.roc`, `zig_library.roc`);
- the Sindri files that define the action key, the input tree and the toolchain digest (`action_cache.zig`, `merkle.zig`, `toolchains.zig`).

The writers are the ones that write the Zig C-dependency disk ([0022](0022-sindri-zig-c-cache-sticky-disk.md)): the checks that `pipeline-release.yaml` dispatches on the release PR, with `commit: if-missing`. On an empty disk, the step after `sync --check` copies `.sindri/cas` to the disk without the archives WORKSPACE.kdl pins by sha256, then marks it complete. In a dispatched run nothing else has run in the workspace by then. Pull requests mount the disk with `commit: false`.

## Alternatives rejected

- `actions/cache` keyed the same way: a pull request can read only caches written on its own branch, its base branch or the default branch. No job on main runs the checks, and the release PR's dispatched run writes to the release branch's scope, so every pull request would start cold.
- Publishing the module with the `sindri-prebuilt` release assets and fetching it by hash: `wasm=` would need a fetch path in Sindri and a release step. That is more moving parts for a 1.3 MB cache entry.
- The remote cache ([0037](0037-sindri-remote-cache-client.md)): `sync` does not go through it, and CI cannot reach Draupnir yet.
- Building the module in Debug: not faster.
- Sharing the Zig C-dependency disk: it is mounted only when a check compiles Sindri, and its key ignores the resolver's sources.

## Consequences

- A pull request that changes the resolver, its dependencies or a key file misses and builds the module, as before.
- The release PR's checks are dispatched only after a Sindri change records prebuilt binaries. A resolver-only change merged to main therefore stays a miss until the next such run, or until the owner dispatches `on-pull-request.yaml` on the release branch.
- A new input of the genrule that sits outside the key leaves the key unchanged, and the disk keeps an entry that no longer hits. That costs speed, not correctness: Sindri computes its own key and rebuilds. Add such a file to `PACKAGES` or `EXTRA_KEY_FILES` (`libs/zig/sync-typescript/AGENTS.md`).
- An entry is about 1.3 MB. Blacksmith evicts sticky disks after 7 days unused.

## Links

- #324, #278, PR #325; `.github/actions/sync-cache/`, `.github/workflows/reusable-ci.yaml`.
