# 0057. Sindri `--affected`: the reserved `all-packages` tag marks targets that act on every Bun workspace package

- Status: Accepted
- Date: 2026-11-29

## Context

[0031](0031-sindri-affected-bun-lockfile.md) attributes a Bun lockfile change to the workspace packages whose dependencies changed. A target is reached when it reads the lockfile and it or a dep belongs to a package at or below a changed one. Its consequences accepted that a root-package target which installs or runs over every workspace package (`//:install`, `//:test`, the non-hermetic `//:check`) counts as the root package only, so a dependency change in `apps/draupnir` does not select it (#291). This record supersedes that consequence; the rest of 0031 stands.

## Decision

- `all-packages` is a reserved tag, like `manual`: always valid, never declared in `WORKSPACE.kdl`.
- In `affected.bunAffected`, a target tagged `all-packages` is in scope for a change attributed to any workspace package. It must still read the changed file (list it in `srcs`, or have a dep that does), so the tag never reaches a target that does not use the package store. Its dependents follow through `deps` as usual.
- The root `BUILD.kdl` tags `//:install`, `//:check` and `//:test`.

## Alternatives rejected

- A `WORKSPACE.kdl` list of rule kinds whose root-package targets act on every package: it keys on the rule name, which is coarser than the target (a `bun_test` in a package is not workspace-wide), and is a second place to keep in sync with `BUILD.kdl`.
- Having the rule declare it: `--affected` loads the graph without evaluating rules, and evaluating them would cost the selection most of its speed (the same reason 0031 rejected reading "uses Bun packages" from the rules).
- Treating every root-package target that lists the lockfile in its own `srcs` as workspace-wide: `//:bun-workspace` does, and every Bun target depends on it, so any lockfile change would reach every Bun target again.

The owner chose the reserved tag (#291).

## Consequences

- A dependency change in one package also selects the tagged root targets. Forgetting the tag on a new workspace-wide target silently under-selects it, which is the gap 0031 accepted.
- `//:check` is `ci=always`, and `//:install` and `//:test` carry no `ci` tag, so CI selection is unchanged; local `sindri run --affected` gains them.

## Links

- #291, [0031](0031-sindri-affected-bun-lockfile.md)
- `apps/sindri/src/engine/affected.zig`, `apps/sindri/src/loader/target_tags.zig`, [`apps/sindri/README.md`](../../apps/sindri/README.md) (Affected targets)
