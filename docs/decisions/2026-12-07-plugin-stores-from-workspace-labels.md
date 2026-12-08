# Plugin stores from workspace labels

- Status: Accepted
- Date: 2026-12-07
- Supersedes: [2026-12-07-sindri-plugins-sync-and-store](2026-12-07-sindri-plugins-sync-and-store.md) (the bullet that a `wasm="//label"` plugin cannot serve a store)

## Context

A `plugin` may name its module as a workspace label (`wasm="//pkg:target"`), and `sindri sync` builds such a plugin before it runs. A store could not use one: a store's key contains the plugin module's sha256, keys are fixed before analysis, and a label's module is only known once the label is built. hoddmimir issue 1106 asks for stores whose plugin is built in the workspace, so that a plugin can be developed next to the stores that use it without releasing it first.

## Decision

- **Build up front, before the keys.** Before a build, run, test or check computes store keys, Sindri builds every `wasm="//label"` plugin that serves at least one `store`, all of them in one nested build. Each label must have exactly one `.wasm` output, the rule `sindri sync` already applies (one shared implementation). The output (`sindri-out/<path>`) is then treated as a `wasm="<workspace path>"` module: its sha256 goes into the store key, and the install loads it from that path and fails if it changed since it was hashed.
- **Only store-serving label plugins.** A label plugin used only by `sync` is not built by a build. A workspace without a store-serving label plugin runs no nested build and gets no new key input, so its builds are unchanged.
- **The cycle rule.** The nested build builds no plugin itself, and leaves every store whose plugin is a label unresolved. An action in it that requests such a store fails at analysis: `rule for //a:b requested store 's', but its plugin "x" is built from //pkg:wasm, and building that label needs the store itself; pin the plugin by url=/sha256= or a workspace file path`.

## Alternatives rejected

- **Building the plugin lazily, in the middle of analysis, when an action first requests the store:** store keys are computed before analysis and enter action keys during it, so the key would not be known when it is needed; analysis would also have to pause for a second build.
- **Recording each label module's hash in `WORKSPACE.kdl` (or a file beside it):** a second pin to keep in sync with the source, updated by hand or by a check after every change to the plugin, which is what a workspace-built plugin is meant to avoid.

## Consequences

- A build in a workspace with a store-serving label plugin always runs the nested build first; it is cached like any build, so an unchanged plugin costs an action-cache lookup.
- A label plugin's own build cannot use any store whose plugin is a label, not only its own; such a plugin has to be pinned by `url=`/`sha256=` or a workspace file.

## Links

- hoddmimir issue 1106.
- [2026-12-07-sindri-plugins-sync-and-store](2026-12-07-sindri-plugins-sync-and-store.md).
- `apps/sindri/src/engine/pipeline.zig` (`buildStorePlugins`, `buildWasmModules`), `apps/sindri/src/engine/toolchains.zig`, `apps/sindri/README.md#store-capability`.
