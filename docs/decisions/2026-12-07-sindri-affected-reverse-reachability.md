# Sindri finds lockfile-affected workspaces by reverse reachability

- Status: Accepted
- Date: 2026-12-07

## Context

hoddmimir issue 677, from the owner's performance audit of Sindri, proposed three unverified optimisations: a struct-of-arrays, CSR-adjacency `query_graph.Graph` with a word-level `except`; reverse breadth-first search and changed-file indexing in `affected.zig`; and linear-time `**` matching in `gitignore.zig`. Each was measured first with timing tests built in `ReleaseFast` on an Apple-silicon Mac (not committed), on synthetic inputs well above this workspace's size: 20,000 targets with up to six dependencies and ten sources each, and `bun.lock` files of 50, 200 and 1,000 workspaces over a chain of 2,000 packages.

| Measurement | Before | After |
| --- | --- | --- |
| `directlyAffected`, 2 changed files, 200,000 sources | 88 ms | 0.21 ms |
| `diffBunLockfile`, 50 workspaces, unrelated package added | 16 ms | 4.4 ms |
| `diffBunLockfile`, 200 workspaces | 61 ms | 4.7 ms |
| `diffBunLockfile`, 1,000 workspaces | 466 ms | 7.2 ms |

The remaining `diffBunLockfile` time is parsing both lockfiles.

## Decision

- `directlyAffected` indexes the few changed files by every directory prefix of their paths, then looks up each target's package, instead of allocating `package/src` for every source of every target and hashing it.
- `diffBunLockfile` builds, per lockfile side, the reverse of the edges its per-workspace search followed (workspace to dependency name, name to dependency name, name to linked or same-named workspace) and walks it once from the changed names and workspaces. A workspace is affected exactly when that walk reaches it, as it was when one of its forward searches reached a change, but in time linear in the lockfile instead of once per workspace.

Both were checked against the old code by a randomized differential test (not committed): 16,000 valid pairs of generated lockfiles, half with a partial result, and 50,000 generated target and change sets, including root packages, nested packages, `BUILD.kdl` sources, deletions with owner packages and empty path segments, gave identical results. The existing tests are unchanged.

## Alternatives rejected

- **CSR and struct-of-arrays `query_graph.Graph`, word-level `except`:** on the 20,000-node graph, `Graph.init` takes 9 ms, `deps` of every node 0.19 ms, `rdeps` 0.55 ms and `except` of a half-full set 12 µs; `except` already skips clear words through the set iterator. Loading 20,000 targets costs far more, so no layout change can make a measurable difference to `sindri query`.
- **One shared CSR `ReverseGraph` instead of one per `bunAffected` call and `affectedAmong`:** building it takes 5.5 ms at 20,000 targets, and the extra builds happen only when a lockfile or root manifest changed, at most once each. Sharing it means changing `selection.zig`'s calls for a few milliseconds on a workspace ten times this one's size.
- **Linear-time `**` matching in `gitignore.zig`:** already done. Since [`2026-12-07-gitignore-anchored-rules-without-segment-limit`](2026-12-07-gitignore-anchored-rules-without-segment-limit.md), an anchored rule backtracks only to its last `**`, which bounds it by the rule's segments times the path's. A rule of 200 `**/a/` segments against a 400-segment path that does not match takes 5.2 µs, a tenth of that size 0.58 µs, and an ordinary `**/dist/**` rule 74 ns. Parsing segments once in `parse` would save an `indexOfScalar` per segment.

## Consequences

- `sindri affected` and `--affected` selections cost time linear in the lockfile and the number of targets, with no per-source allocation.
- The graph and gitignore code are unchanged; a later proposal for them needs a workload where they show up in a profile.

## Links

- hoddmimir issue 677
- `apps/sindri/src/engine/affected.zig`, `apps/sindri/src/engine/query_graph.zig`, `apps/sindri/src/loader/gitignore.zig`
