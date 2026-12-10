# WORKSPACE.kdl declares no stores

- Status: Accepted
- Date: 2026-12-10
- Supersedes: [2026-12-10-store-lock-files-in-one-child-node](2026-12-10-store-lock-files-in-one-child-node.md), [2026-12-10-target-defined-plugin-stores](2026-12-10-target-defined-plugin-stores.md) (its coexistence of both store mechanisms, and its "Protocol" note that the store request carries the owning label where it carried the store name), [2026-12-10-affected-learns-target-defined-stores](2026-12-10-affected-learns-target-defined-stores.md) (its "Protocol" decision: affected protocol 2 naming a store by `name`)

## Context

Story 6 of the target-defined stores series (Regent issue HM-277). Stories 1 to 5 moved every store in this repository to a target (`go_workspace`, `cargo_workspace`, `bun_workspace`, `terraform_module`, `plugin_store`) while `WORKSPACE.kdl` `store` children kept working beside them. What remained of the old mechanism: the `store` parser, the stores keyed before the graph loads and requested by name in `toolchains`, the `stores` field of the sync request, the store's name in the store protocol, the WORKSPACE.kdl stores sent to `affected` plugins, and the `--affected` rule that made a plugin node with store children count in a WORKSPACE.kdl change.

## Decision

- **Loader.** A `plugin` node takes only `sync` and `affected` children. A `store` child fails the load, naming the owning-target forms and the role-and-label request.
- **Engine.** The fixed-key store set and name-based store requests are gone: a name in `toolchains` is a toolchain or `rule_scripts`, and a store is requested only as `{"role", "label"}`. A role may not be a toolchain name or `rule_scripts`.
- **Sync protocol 3.** The `declare` and `resolve` requests no longer carry `stores`.
- **Store protocol 4.** The `store` and `check` requests no longer carry the store's name (it was the owning label since story 1); a plugin learns everything it needs from the lock files and the platform. Sindri keeps the label for its own messages.
- **Affected protocol 3.** Each entry of `stores` is `{"label", "lockfiles"}` and the read-round answer is `"store": {"label", "files", "missing"}`; the plugin's `read` still names the store in `"store"`, by label.
- **`--affected` and WORKSPACE.kdl.** A plugin node counts in a WORKSPACE.kdl change by its module pin only (`wasm=`, or `url=` and `sha256=`): any target may define a store served by any plugin, and the store key holds the module's sha256, so a changed pin or a removed plugin is global. Its `sync` and `affected` children never count, nor does a newly added plugin, which no existing key can name.
- **Label plugins.** Every `wasm="//label"` plugin stays built before analysis, as story 1 decided: nothing marks a plugin as serving a store now that `store` children are gone, and its module sha256 is needed when a defining target is analysed.

## Alternatives rejected

- **Keeping `store` as a deprecated alias** that registers a target-like store: two ways to declare the same thing, which is what the series removes; the owner's steer allows the break.
- **Marking store-serving plugins** with a new `WORKSPACE.kdl` property so only those are pre-built: it brings back a per-plugin declaration that has to agree with the targets; building every label plugin is one cached build.
- **Making a plugin pin change affect only the targets that define its stores:** it needs the analysis of every `StoreInfo` target to learn their plugins, for an edit that is rare (this repository's plugins are labels, whose module changes do not touch WORKSPACE.kdl); global is the safe answer.
- **Dropping `stores` from the affected request** as from the sync request: the Go plugin's narrowing needs to know which store holds a changed lock file, so the field stays and names the store by label.

## Consequences

- Breaking for workspaces: delete every `store` child of a `plugin` node and define the store with its owning target; request it by role and label. A rule that named a store in `toolchains` must request it in `stores`.
- Breaking for plugins: speak sync 3, store 4 and affected 3. Plugins pinned by `url=`/`sha256=` must be re-pinned to a release that does.
- A repin of a sync-only plugin is now a global `--affected` change.

## Links

- Regent issues HM-272 to HM-277 (parent HM-199).
- `apps/sindri/src/loader/workspace.zig` (`parsePlugin`), `apps/sindri/src/engine/affected.zig` (`workspaceFingerprints`), `apps/sindri/README.md#plugins`.
