# Go `--affected` narrows from the module store, without a committed map

- Status: Accepted
- Date: 2026-12-09
- Supersedes: [2026-12-09-go-affected-from-a-dependency-map](2026-12-09-go-affected-from-a-dependency-map.md), [2026-12-09-sindri-affected-plugin-capability](2026-12-09-sindri-affected-plugin-capability.md) (affected protocol 1: an affected plugin now reads its own store)

## Context

The dependency map design committed a generated `sindri-go-deps.json` per Go workspace root, because an affected plugin saw only workspace files. From workspace files alone, the third-party part of a package's import closure is unknown. The owner does not want generated files committed to consuming repositories for the sake of one plugin. `--affected` does not have to read only workspace files: an affected plugin may read its own store. The plugin stays a pure Wasm module with no I/O; Sindri does the reading.

## Decision

- **Affected protocol 2: a plugin reads its own store.** The `affected` request carries `stores`, the stores declared on the plugin's node, and a `round`. Besides a final answer, the plugin may answer `read` with a store name, store-relative paths and an opaque `state`. Sindri materialises the store if it is not on disk yet, exactly as a build would for the host platform (same key, fetch, pin verification and check round). It then calls again with the files it read, the paths it did not find (`missing`) and the `state` unchanged. A path is a file, or a directory plus a pattern in its last segment, listed without recursion; `**` is refused. So a read never loads a whole module tree the plugin did not name. Each call is a fresh instance, so the plugin carries summaries of what it read in `state`, not the files. Caps bound a run at 64 rounds, 4096 paths per read, 100000 files, 256 MiB and 64 MiB of state, and any cap hit falls back. Sindri still loads no Wasm and touches no store unless a changed file is claimed. Protocol 1 is dropped ([2026-12-08-sindri-speaks-only-current-protocols](2026-12-08-sindri-speaks-only-current-protocols.md)).
- **plugin-go computes import closures from the head store.** For each root whose lock files changed, it reads the module graph's `go.mod` files and, following imports from each candidate's package, each reached package directory's `.go` files. It reads only the store of the working-tree lock files; the merge base's store is never materialised. Build constraints are ignored except `ignore`, so the closure is a superset over platforms and custom tags. This removes the map's custom-tag gap. An import is checked against every module path that is a path prefix of it.
- **Stable modules.** Module `x` is *stable* when all of these hold:
  - it is neither replaced by another module nor excluded;
  - its zip pins across the root's `go.sum` and `go.work.sum` files are identical at both revisions and name at most one version;
  - with one pinned version `v`, the plugin's head module graph selects `v`;
  - either (a) the workspace `require` lines for `x` are unchanged and their highest version is `v`, or (b) `x` is not reachable in the module graph from any requirement whose version set changed, and every such old requirement's `go.mod` is in the head store with the same hash.

  The head graph follows Go's `readModGraph`. Its roots are every workspace module's requirements. A pruned node (`go` 1.17 or later) contributes its own requirements, and an unpruned node is expanded transitively. Selection is the highest version.
- **Keep rules.** A Go candidate is kept when its closure checks a module that is not stable, or when its module's non-`require` directives changed (the map design's directive rule). Every Go candidate of a root is kept when `go.work` changed, a `replace` or `exclude` changed, a local replacement's `go.mod` changed, a `/go.mod` hash changed for one version, a `go.mod` the graph needs is missing from the store, no declared store lists the root's lock files, or the root cannot be read at a revision. A module reached by the closure whose `.ziphash` is missing from the store makes the plugin answer `global`. Non-Go readers and readers of uncovered lock files are always kept, and `go_workspace` targets are never named.

## Why the head store is enough

Take a candidate T that is not kept, whose own and workspace-dependency sources are unchanged. Changed sources make T affected anyway, through ordinary `srcs` and deps. Its module's directives and the root's `go.work`, `replace` and `exclude` lines are unchanged too, or T would be kept.

Claim: every package T compiles resolves to the same module, version and content at both revisions.

The proof is by induction over T's real import graph at the merge base. That graph is a subset of the head scan, because importing packages have identical content and the scan ignores constraints. Let P be an import in it, and let x be the module that provides P at either revision. x is a path prefix of P, so the head scan checked x and found it stable.

- By the pins rule, x has the same single zip pin `v` at both revisions, so its content is identical. Go refuses a module whose zip is not pinned, so x is used at `v` or not at all.
- Under (a), x is a root at `v` at both revisions, so it is in both build lists. At head, Go selects `v`, the graph rule. At the base, Go selects at least `v`, and only `v` is pinned.
- Under (b), the edges into x come only from nodes whose paths from the roots contain no changed requirement. Those paths, and the nodes' `go.mod` contents (same version, same hash), are the same at both revisions. So x's membership and selected version are the same at both revisions.

The same holds for every other path prefix of P. Each has the same membership and content at both revisions, so P resolves the same way: to x, ambiguously, or not at all. A module reachable only from a removed requirement is either a root (a), or makes (b) fail because that requirement's old `go.mod` is not in the head store. That is the workspace-mode counter-example: the old version of a bumped module raised a module that another package imports. It is why (b) demands the old `go.mod`s and keeps the candidate otherwise.

The argument assumes that each revision's build of T loads only modules its lock files pin, as Go enforces with `-mod=readonly`. (a) relies on this at the merge base for a root module whose selection a removed requirement raised. A merge base where T did not build, because its `go.sum` lacked the raised version, is not detected. Main would already be red for T.

## Measured costs

Selection time for `sindri query --affected=HEAD --output=json //...`, binary run directly, on an M-series laptop (hyperfine means; single runs where marked):

| Workspace | Change | Before | After |
|---|---|---|---|
| this repository | none claimed (no change) | 98 ms | 98 ms |
| this repository, with the change (more targets) | none claimed | | 105 ms |
| this repository | `go.sum`: uuid v1.6.0 to v1.5.0, warm store (4 rounds, 54 files, 0.6 MB) | | 157 ms |
| this repository | same, cold store (one run, includes the download) | | 1.97 s |
| synthetic, 166 modules pinned, 26 packages | none claimed | | 54 to 63 ms |
| synthetic | uuid bump, warm (9 rounds, 1123 files, 14 MB) | | 286 to 330 ms |
| synthetic | uuid bump, cold (one run) | | 25.0 s |
| synthetic | grpc bump, warm (9 rounds, 1811 files, 21 MB) | | 345 to 363 ms |
| synthetic | grpc bump, cold (one run) | | 10.4 s |
| synthetic | unused `go.sum` lines, warm (10 rounds, 10046 files, 126 MB) | | 1.49 s |

With no claimed file changed nothing changes: no Wasm is loaded and no store is touched (the 7 ms between the two checkouts of this repository is the larger target graph, not the plugin). A warm store costs the read rounds over the files the plugin names; a cold store is dominated by the materialisation, the same download a build of any Go target does next. No per-module cache was added: the warm numbers are well under the cost of building what a fallback would select. The widest case, a `go.sum` change no package can see, reads every package any candidate reaches; a much larger workspace can hit the run's file or byte cap there, and then falls back.

## Alternatives rejected

- **Keep the committed map.** The owner rejected generated files in consuming repositories.
- **Materialise the merge base's store as well and compare two closures.** This costs a second store download per lock-file change. It also needs the same graph reasoning to tell a selection change from a scan superset, so it buys nothing over (b), whose old `go.mod`s are usually still pinned at head.
- **Reading whole module trees with `**` globs.** One round, but this loads every file of every reached module, tests and testdata included. Package directories keep reads to what the closure needs.
- **Re-sending every store file each round instead of `state`.** Transfer and parsing grow quadratically with the number of rounds.
- **Running `go list` during `--affected`.** This needs the toolchain and runs outside the pure plugin model.

## Consequences

- A consuming workspace declares the plugin's store, `affected` claims and sync, and commits only `BUILD.kdl`. `go_deps`, `go_deps_check` and `sindri-go-deps.json` are gone.
- The first `--affected` run after a lock-file change materialises the head store when no build has. On CI this is the same download the Go builds then reuse.
- A root with two zip-pinned versions of a module (common across a `go.work`'s per-module `go.sum` files) treats that module as changed on every lock-file change. This over-selects but never under-selects.
- Removing `go_deps`/`go_deps_check` and moving to affected protocol 2 is breaking for `build-rules`, `sindri-rule`, plugin-go and Sindri.

## Links

- `apps/sindri/README.md` (Writing an affected plugin, Affected targets), `apps/sindri/src/engine/affected_plugin.zig`, `apps/sindri/src/engine/selection.zig`
- `libs/zig/plugin-go/README.md` (Affected), `libs/zig/plugin-go/src/affected.zig`
- [2026-12-09-go-modules-from-a-plugin-store](2026-12-09-go-modules-from-a-plugin-store.md)
