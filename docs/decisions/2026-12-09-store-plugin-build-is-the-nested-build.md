# A build of only store plugins is the nested build

- Status: Accepted
- Date: 2026-12-09
- Supersedes: [2026-12-07-plugin-stores-from-workspace-labels](2026-12-07-plugin-stores-from-workspace-labels.md) (the consequence that every build with a store-serving label plugin runs the nested build first)

## Context

Every build in a workspace with a store-serving `wasm="//label"` plugin first builds those plugins in a nested build. The record this one amends expected an unchanged plugin to cost an action-cache lookup; it costs a whole second pipeline start: the workspace is parsed again, the caches and the Wasm host are opened again and the graph is loaded and analysed again. Measured on this repository (Apple silicon, warm), that is about 45 ms of a 105 ms no-op build. `sindri sync` and `--affected` build the plugin labels themselves (`buildWasmModules`), so each such build ran the nested build for the same labels and then built them again (HM-200).

## Decision

When every target of a build is the label of a store-serving plugin, the build skips the nested build and builds them under the nested build's rule: every store whose plugin is a label stays unresolved, so a plugin whose own build requests such a store fails with the same message. The targets are compared as canonical labels; a pattern, an exclusion or `--all-rules` keeps the nested build. A build of anything else still runs the nested build first.

## Alternatives rejected

- **Setting `building_store_plugins` in the CLI's module builder (`sync`, `--affected`):** a `sync`-only label plugin is built there too, and may use a store served by another label plugin; it would lose that store.
- **Building a store plugin only when a selected target uses one of its stores, sharing the outer build's caches and Wasm host:** removes the nested build from ordinary builds, but store keys are fixed before analysis, which is why the record this one amends builds up front; it is a larger design change, left to a follow-up.

## Consequences

- `sindri sync` with only store-serving label plugins runs one pipeline instead of two (`sync --check` here: 135 ms to 91 ms), and an `--affected` selection that builds such a plugin one instead of two.
- An ordinary build still pays the nested build.

## Links

- [2026-12-07-plugin-stores-from-workspace-labels](2026-12-07-plugin-stores-from-workspace-labels.md).
- `apps/sindri/src/engine/pipeline.zig` (`buildStorePlugins`, `onlyStorePluginLabels`).
