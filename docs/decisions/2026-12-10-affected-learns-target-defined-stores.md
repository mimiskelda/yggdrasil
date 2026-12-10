# --affected learns target-defined stores by analysing their owners

- Status: Accepted
- Date: 2026-12-10
- Supersedes: [2026-12-10-target-defined-plugin-stores](2026-12-10-target-defined-plugin-stores.md) (its "Later stories" line on `--affected`, which this record makes precise)

## Context

`--affected` ran before any analysis: an `affected` plugin got the stores of its `WORKSPACE.kdl` node, keyed from the lock files `WORKSPACE.kdl` listed. A store defined by a target (story 1, HM-272) is known only once that target's rule has run, so selection has to evaluate something. Story 1's record said selection analyses the targets whose srcs hold the changed lock files. Issue HM-273 records the review's recommendation (the plugin names a candidate's workspace target and selection analyses that one target) and a fallback (a static engine-level node on the target that the index parse can read).

## Decision

- **Which targets.** When a plugin is called, selection analyses the candidates (the loaded targets that read one of its changed claimed files) whose rule declares `StoreInfo`. The rule's declaration is read before any evaluation, so a `go_library` that reads `go.sum` through its deps is never analysed, while `go_workspace` is, also when only its `go.work` or a `go.mod` changed. A target that defines a store must therefore declare `StoreInfo`; the owning rules already return it.
- **How.** The command hands selection an analyser (`plugin.StoreAnalyzer`, like the module builder): `pipeline.analyzeStores` runs the ordinary analysis of those labels and their deps, with no remote, no action run, and without building label plugins (the analysis only needs the `store` output; selection keys the store itself from the plugin module it already loaded and the working-tree lock files, with the target store key a build uses).
- **Protocol.** Affected protocol 2 is unchanged: a target-defined store appears in `stores` after the `WORKSPACE.kdl` ones, with the defining label as its `name`, and a `read` names it by that label. A label cannot collide with a store name, and the plugins already treat the name as opaque.
- **Failure.** A store-defining candidate that cannot be analysed (its rule fails, or a command without an analyser) falls that plugin back to every reader, as any other unknown does.
- **Go.** `go_workspace` defines its store from its `go.sum` and `go.work.sum` srcs and always returns `StoreInfo`; a Go workspace with neither defines no store and its actions mount none.

## Alternatives rejected

- **The plugin names the workspace target to analyse:** an extra protocol round, and the plugin would have to know labels the engine already has; the declared providers answer the same question before any call.
- **A static engine-level node on the target, read by the index parse:** a second way to say what the rule already says, which every workspace author would have to keep in sync.
- **Analysing every candidate:** a candidate can be any target that reaches the lock file through its deps, so this would evaluate most of a language's graph for a one-line `go.sum` change.

## Consequences

- A change to a store's lock file is an ordinary per-target change; no lock file is a global input.
- `--affected` evaluates rules for the first time, only for a called plugin's store-defining readers; their rules compile through the usual rule cache.
- For rule authors: a rule that sets the `store` output must declare `StoreInfo`, or `--affected` never learns its store (its plugin then finds no store for the change and keeps the candidates).

## Links

- Regent issue HM-273 (parent HM-199).
- `apps/sindri/src/engine/selection.zig` (`targetDefinedStores`, `ensurePluginStore`), `apps/sindri/src/engine/pipeline.zig` (`analyzeStores`), `apps/sindri/README.md#affected-targets`.
