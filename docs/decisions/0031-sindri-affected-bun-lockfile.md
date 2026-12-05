# 0031. `--affected` attributes a Bun lockfile or root manifest change to the packages whose dependencies changed

- Status: Accepted
- Date: 2026-11-29

## Context

`WORKSPACE.kdl` listed `package.json` and `bun.lock` as `affected` global inputs, so a change to either marked every target affected. PR #261 added dependencies to `apps/draupnir` only and ran all 32 `ci=affected` targets, Zig and Roc ones included. The owner chose the precise rule over a partial one (#266): a target is affected by such a change only when the dependencies it actually resolves changed. A false "affected" is acceptable; a missed one is not, so anything that cannot be attributed stays global.

## Decision

- **Which files.** For each `bun_packages` declaration, its `lockfile` and the `package.json` in the lockfile's directory (the Bun workspace root) get this rule. No file names are hard-coded.
- **Lockfile diff** (`affected.diffBunLockfile`, pure; base and head texts passed in). Each side is read with `bun_lock.parseDocument`.
  - A workspace package changed when its `workspaces` entry changed: a direct dependency added, removed or re-ranged, a new or removed package.
  - It also changed when its dependency closure on either side reaches a changed name. The closure is its declared deps, then every `packages` entry installed under a reached name (the last component of the key), their `dependencies`, `optionalDependencies` and `peerDependencies`, and the workspace packages they link to. A name changed when the set of its entries (key and value: version, integrity, metadata) differs.
  - Names are compared as a whole, so when one of several versions of a name changes, every package that reaches the name counts. That is a false positive Bun's real resolution would avoid, but it needs no copy of Bun's resolution algorithm.
  - Every other top-level field (`lockfileVersion`, `configVersion`, `overrides`, `patchedDependencies`, `catalog`, ...) is global when it changes.
- **Root manifest** (`affected.diffRootManifest`). Equal JSON values (formatting, key order) reach nothing. Any other change is attributed to the root package `""`. Its dependencies sit in the root `node_modules`, which every package resolves through. Its other fields (`workspaces`, `overrides`, `patchedDependencies`, `trustedDependencies`, `scripts`) reach every package's install, or `//:bun-workspace`, which every Bun target depends on. No field reaches only some packages.
- **Which targets** (`affected.bunAffected`). A target is directly affected when both hold:
  - It reads the file. It lists the file in `srcs`, or a transitive dep does. Bun actions get the lockfile through `//:bun-workspace` and fail without it, so this is the targets that use the package store. Zig and Roc targets never qualify.
  - It, or a transitive dep, belongs to a Sindri package at or below a changed workspace package. A package resolves through its own `node_modules` and every enclosing one, and a target runs the code of its deps.

  The usual rule then adds dependents through `deps`. The changed file does not count as a changed `src` of the targets that list it.
- **Fallback.** These are treated as a global input, with a stderr note and the reason in `--output=json` (`bun_inputs[].fallback`): an added or deleted lockfile or manifest, one Sindri cannot parse, an unknown `lockfileVersion`, and a changed top-level field.
- `WORKSPACE.kdl` no longer lists `package.json` and `bun.lock` in `global_inputs`.

## Alternatives rejected

- **Dropping only the global inputs** (the partial rule). `bun.lock` is a `src` of `//:bun-workspace`, so every Bun target would still be affected by every lockfile change. The owner chose the precise rule.
- **Reproducing Bun's resolution per key** (nested `parent/name` lookup). It is more precise when several versions coexist, but it depends on Bun's hoisting details and silently misses a change if they differ. The per-name comparison only over-approximates.
- **Deciding "uses Bun packages" from the rules' toolchain requests.** `--affected` loads the graph without evaluating rules, and evaluating them would cost the selection most of its speed. Reading the lockfile through `srcs` is an exact proxy, because an installing action fails without it.
- **Attributing root-only manifest fields (`scripts`, `name`) to root-package targets only.** `//:bun-workspace` is a root-package target that every Bun target depends on, so the rule would reach everything anyway.

## Consequences

- A dependency change in one package runs that package's Bun targets and their dependents, not the whole workspace. Changes to the root's dependencies or to the root manifest still run every Bun target, but no Zig or Roc target.
- A root-package target that runs over every workspace (`//:install`, the non-hermetic `//:check`) is attributed to the root package. It is not selected by a change to another package's dependencies. Hermetic actions see only the files they declare, so this matters only for targets whose inputs `--affected` cannot see anyway (they are `ci=always`).
- The lockfile is parsed twice, and only when it changed.

## Links

- #266, PR #261 (the run that prompted it), [0021](0021-bun-offline-package-store.md) (the package store)
- `apps/sindri/src/engine/affected.zig`, `apps/sindri/src/engine/selection.zig`, [`apps/sindri/README.md`](../../apps/sindri/README.md) (Affected targets)
