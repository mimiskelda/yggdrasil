# Plugin stores are defined by targets

- Status: Accepted
- Date: 2026-12-10
- Supersedes: [2026-12-07-plugin-stores-from-workspace-labels](2026-12-07-plugin-stores-from-workspace-labels.md) (building only the label plugins that serve a `store`, and keys fixed before analysis), [2026-12-09-go-modules-from-a-plugin-store](2026-12-09-go-modules-from-a-plugin-store.md) (the go.sum files listed in `WORKSPACE.kdl` and its "Reading go.work" rejection, where they conflict with this record), [2026-12-09-store-plugin-build-is-the-nested-build](2026-12-09-store-plugin-build-is-the-nested-build.md) (its "store-serving label plugins", now every label plugin), [2026-12-10-store-lock-files-in-one-child-node](2026-12-10-store-lock-files-in-one-child-node.md) (once story 6 removes `store` nodes)

## Context

A plugin store is declared in `WORKSPACE.kdl` (`plugin "go" { store "go_modules" { lockfile "go.sum" } }`), keyed before the graph loads, and requested by its name like a toolchain. Every lock file a workspace adds has to be listed there by hand, so `sindri sync` cannot maintain stores, and a store's name lives both in `WORKSPACE.kdl` and in every target that uses it. The owner approved a model in which a store is defined by the target that owns its lock files (HM-272 to HM-277); the owner's steer was to build the ideal, with breaking protocol and file-format changes listed for downstream workspaces in each pull request.

## Decision

**Definition.** A rule output may carry `store`: `{"plugin": "<name>", "lockfiles": ["<path>", ...]}`. The plugin is a `plugin` node of `WORKSPACE.kdl`; the lock files are an ordered subset of the target's own srcs, as workspace paths. The rule stays pure: it picks the files by name and never reads them. The owning rules are `go_workspace`, `cargo_workspace` and `bun_workspace` (new), `terraform_module`, and a generic `plugin_store` rule (`plugin` plus its srcs, in order) for fixtures and stores with no natural owner. The store is identified by the owning target's label. A `plugin` node may now have no children at all; story 6 removes the `store` child.

**Key.** The engine registers the store when it analyses the owning target and computes its key then, from digests it already has: `sha256("sindri-target-store-v1", module sha256, each lock file's path and source sha256 in order, os, arch)`. The label and any name are not in the key, so two targets with the same lock set share one install. The host set and, under remote execution, the execution platform's set each register it; registering is guarded by a lock, so it is safe under concurrent analysis. The `WORKSPACE.kdl` stores keep their fixed keys until story 6.

**Consumption.** A consumer gets the store through `deps`: the owning rule returns a `StoreInfo` provider carrying its label, and an action or run spec requests `{"role": "<role>", "label": "<label>"}` in `stores`. The role is the mount name and gives `$SINDRI_TOOLCHAIN_<ROLE>`, so scripts written for a `WORKSPACE.kdl` store keep their variable. At analysis the engine fails an action whose requested label is not the target itself or in its deps closure, names no registered store, repeats a role, or uses a role that is a `WORKSPACE.kdl` toolchain or store name, `rule_scripts` or one of the action's own toolchains. The action key covers each request's role and store key in order, not the label. Generic rules choose the role: `genrule`'s `stores` attribute takes `role=label` entries whose labels must be deps that provide `StoreInfo`.

**Install.** Unchanged: lazy, at execution, verified against the source digests; consumers are keyed by the store's key, not its tree, so a warm action-cache hit never installs or downloads a store. A store is deliberately not an ordinary action output. Remote execution ships each request as its role and tree digest, as for toolchains. The plugin's `store` request carries the owning label where it carried the store name.

**Label plugins.** Keys are now computed during analysis, but the plugin module's sha256 is still needed then, and a plugin cannot be known to serve a store until a target is analysed. So every `wasm="//label"` plugin is built before analysis in the nested build (when every target of a build is such a label, that build builds them itself, as before). In the nested build every store whose plugin is a label stays unresolved; an action requesting one fails with the existing cycle message, now naming the store's label and role.

**Later stories.**
- `--affected` (story 2): selection learns stores from targets, not `WORKSPACE.kdl`. A store is known by analysing the targets whose srcs hold the changed lock files the plugin claims (the loaded graph names them); their store definitions are sent to the `affected` plugin, named by label, and reads go through the same lazy install.
- Go, Rust, Bun and Terraform (stories 2 to 5) move their workspace rules to define stores and their consumers to request them through the workspace provider, with the language's conventional role (`go_modules`, `cargo_crates`, `bun_packages`, ...). `sync` writes only the owning target in `BUILD.kdl`; naming, drift, removal and `(keep)` are ordinary sync behaviour, and sync never writes `WORKSPACE.kdl`.
- Story 6 removes `store` from `WORKSPACE.kdl`, the fixed-key store set and the name-based store requests.

**Rule protocol 5.** The rule protocol carries the new `store` output and `stores` requests, so it goes from 4 to 5; Sindri speaks only 5.

## Alternatives rejected

- **`sync` writing `store` nodes into `WORKSPACE.kdl`:** every derived edit would be a global change for `--affected`, and a store's name would still live in two places.
- **Discovering stores at load time** (walking the workspace for lock files): a workspace walk on every build, and the plugin would have to run before keys exist.
- **A store as an ordinary action output:** a consumer would be keyed by the store's tree, so a warm cache hit would first have to install the store to learn that tree.
- **Building a label plugin lazily, when analysis first meets a store it serves:** analysis would pause for a second pipeline; left as a possible follow-up, since building every label plugin up front is one cached build.
- **Requiring the store label to be a direct dep:** a provider that forwards the label through an intermediate target (a library depending on the workspace target) is the expected shape for the language rules, so the deps closure is checked instead.

## Consequences

- Breaking for rules: Sindri speaks rule protocol 5 only; rules pinned for protocol 4 must be updated with it.
- Breaking for workspaces with a label plugin used only by `sync`: a build now builds it first (cached), and a build fails if that plugin cannot build. Pin such a plugin by `url=`/`sha256=` or a workspace path to avoid it.
- Both store mechanisms coexist until story 6; a role may not shadow a `WORKSPACE.kdl` store name meanwhile.

## Links

- Regent issues HM-272 to HM-277 (parent HM-199).
- [2026-12-07-plugin-stores-from-workspace-labels](2026-12-07-plugin-stores-from-workspace-labels.md), [2026-12-09-go-modules-from-a-plugin-store](2026-12-09-go-modules-from-a-plugin-store.md).
- `apps/sindri/src/engine/toolchains.zig` (`Set.registerStore`, `Set.checkStores`), `apps/sindri/src/engine/pipeline.zig` (`registerStore`, `checkStoreRequests`), `libs/zig/build-rules/plugin_store.zig`, `apps/sindri/README.md#store-capability`.
