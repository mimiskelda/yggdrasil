# A bun_workspace target defines the Bun package store, and the typescript plugin narrows bun.lock changes

- Status: Accepted
- Date: 2026-12-10
- Supersedes: [0031](0031-sindri-affected-bun-lockfile.md) (the engine's `diffBunLockfile`, `diffRootManifest` and `bun_inputs`, and its "treated as a global input" fallback; the diff semantics stay, in the plugin), [2026-12-07-bun-packages-from-the-typescript-plugin](2026-12-07-bun-packages-from-the-typescript-plugin.md) (the `store "bun_packages"` node in `WORKSPACE.kdl` and its request by name)

## Context

Story 4 of the target-defined stores series (HM-275; [2026-12-10-target-defined-plugin-stores](2026-12-10-target-defined-plugin-stores.md), [2026-12-10-affected-learns-target-defined-stores](2026-12-10-affected-learns-target-defined-stores.md)). Bun's package store was a `WORKSPACE.kdl` `store "bun_packages"`, the Bun rules requested it by that name through a constant in `sindri-rule`, and the root `ts_library "bun-workspace"` carried the lock files. `--affected` found `bun.lock` by scanning the `WORKSPACE.kdl` stores for that basename before the graph loaded, and diffed it in the engine ([0031](0031-sindri-affected-bun-lockfile.md)). With the store gone from `WORKSPACE.kdl`, that scan has no source.

## Decision

- **`bun_workspace`.** A new rule owns a Bun workspace's `package.json`, `bun.lock` and `bunfig.toml`. It needs `bun.lock` among its srcs and defines the `typescript` plugin's store from it. It returns `BunWorkspaceInfo` (`store`: its label) and `StoreInfo`, which it declares, so `--affected` learns the store. The root `ts_library "bun-workspace"` becomes `bun_workspace "bun-workspace"`, and the typescript plugin's `sync` writes it at each Bun workspace root in scope (a directory with a `bun.lock`, whose `package.json` is then never a package). So that a workspace can bring the root's three files into a plugin's scope without `include "**"`, a sync package directory is in scope when an `include` pattern names a file directly in it, as `include "package.json" "bun.lock" "bunfig.toml"` does for the root.
- **Consumption.** Installing Bun actions request the store as role `bun_packages` (`$SINDRI_TOOLCHAIN_BUN_PACKAGES`, unchanged for scripts), with the label found in their direct deps' `BunWorkspaceInfo`. `ts_library` forwards its deps' `BunWorkspaceInfo`, so a target that reaches the workspace through a library still finds it. A Bun target that installs and reaches no Bun workspace fails at analysis, naming the fix; one that reaches two different ones fails too. `sindri-rule`'s `bun.package_store` constant is gone.
- **Lock narrowing moves into the typescript plugin's `affected` capability.** The engine no longer knows `bun.lock`: the workspace claims the files (`affected "bun.lock" "package.json"` in this repository) and the plugin answers with the changed workspace packages, using 0031's diff semantics unchanged (workspace entries, dependency closures by name, a changed other top-level field is not attributable). A claimed `package.json` with a `bun.lock` beside it is a root manifest; any other claimed `package.json` names every candidate that reads it, so a member manifest changed together with the lock does not undo the lock's narrowing.
- **Fallback.** What 0031 made a global input (an added or deleted lock, an unparseable one, a changed top-level field) is now the plugin's `global` answer: every target that reads the file is affected, not every target. Every installing Bun target reads `bun.lock` through its workspace dep, and targets that read the whole tree declare `WorkspaceInfo`, so no target that depends on the lock is lost.

## Alternatives rejected

- **Reordering the engine's scan after graph load** (finding `bun.lock` through `bun_workspace` targets): keeps engine-coded Bun knowledge and a second narrowing path beside the plugin protocol, which already gives each plugin its changed claimed files, both revisions and the candidates.
- **Claiming `**/package.json` in this repository:** every member manifest change would load the plugin only to name its readers; the root files are the ones 0031 narrowed. The plugin handles the general claims (`"**/bun.lock" "**/package.json"`) for workspaces with nested Bun workspaces.
- **Forwarding the store through `StoreInfo` on `ts_library`:** `--affected` analyses every candidate whose rule declares `StoreInfo`, so every library reading `bun.lock` would be evaluated for a lock change; a separate `BunWorkspaceInfo` keeps the analysis to the defining target.

## Consequences

- Breaking for workspaces: replace the `store "bun_packages"` node with a `bun_workspace` target (`sindri sync` writes it when the root's `package.json`, `bun.lock` and `bunfig.toml` are in the plugin's `sync` scope), and add `affected "bun.lock" "package.json"` to the typescript plugin node to keep the narrowing. A store named `bun_packages` now conflicts with the role.
- Breaking for `--output=json`: `affected.bun_inputs` is gone; a narrowed lock change appears under `affected.plugin_inputs` as plugin `typescript`, and its stderr note is the plugin note.
- Bun actions' keys change (they request a store by role and label).

## Links

- Regent issue HM-275 (parent HM-199).
- `libs/zig/build-rules/bun_workspace.zig`, `libs/zig/sindri-rule/src/bun.zig`, `libs/zig/plugin-typescript/README.md`, `apps/sindri/README.md#affected-targets`.
