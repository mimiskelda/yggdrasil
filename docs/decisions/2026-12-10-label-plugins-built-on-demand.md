# Label plugins are built on demand, and an invocation executes an action once

- Status: Accepted
- Date: 2026-12-10
- Supersedes: [2026-12-10-target-defined-plugin-stores](2026-12-10-target-defined-plugin-stores.md) (its "Label plugins": every `wasm="//label"` plugin built before analysis, and its rejection of building a label plugin lazily), [2026-12-10-workspace-kdl-declares-no-stores](2026-12-10-workspace-kdl-declares-no-stores.md) (its "Label plugins"), [2026-12-09-store-plugin-build-is-the-nested-build](2026-12-09-store-plugin-build-is-the-nested-build.md) (a build of only label plugins being itself the nested build)

## Context

Since PR #175 every build first built every `wasm="//label"` plugin in a nested build, unless every requested target was one of those labels, because a store's key holds its plugin module's sha256 and a plugin cannot be known to serve a store until a target is analysed. Under `--ci` or a remote backend the scheduler skips local action-cache lookups (`skip_local_action_cache`), so the requested build then executed again what the nested build had just executed. Release run 48673350776 spent about 4.5 of 10.7 minutes of `plugins-publish` this way (HM-282): `//libs/zig/curl:zig-cache` and three plugin genrules ran twice. Every other build paid for the nested build too, even one that requests no store at all: a load, analysis and cache lookups of the plugins' closure on a warm local build, and their re-execution, or remote lookups, on every `--ci` or remote-cache job. The owner's steer: "This is supposed to be a high performance build system"; a build should never execute the same action twice in one invocation.

## Decision

- **Stores of a label plugin are keyed after analysis.** Analysis registers a store whose plugin is an unbuilt label as deferred, and a request for it as requested. Nothing before execution needs the key: analysis only checks that the store exists, and the scheduler reads the key when it computes an action's digest.
- **Plugins are built only when requested.** After analysis, before any action runs, the plugins that serve a requested deferred store are built in one nested build (as before, that nested build cannot use a store of a label plugin), and their stores are keyed from the built module's sha256. A build that requests no such store builds no plugin; analysis-only paths (`analyzeStores`) never build one.
- **An invocation executes an action once.** One record of the action digests the invocation executed or fetched is shared by the nested plugin build, the build that started it, and the plugin builds that `sync`, `--affected` and `query --affected` run in the same command. Under `--ci` or a remote backend, an action in that record is looked up in the local action cache, so a second build in the same invocation reuses it instead of executing it again. A remote executor writes no local action-cache entry, so under `--remote-executor` the record also keeps each result (its output paths and digests, in one arena) and hands it back. Across invocations `--ci` still re-executes everything, so the reproducibility check of `plugins-publish` still compares two executions.
- **Counters.** The profile reports `label_plugins_built` and `actions_repeated` (actions executed again in the same invocation), and the benchmark fixture declares a label plugin that no target needs, so the performance gate fails if a build starts building unneeded plugins or repeating actions again.

## Alternatives rejected

- **Skipping the pre-build when the requested targets include every plugin label** (an option in HM-282): it fixes only the release job, and an ordinary build still builds every plugin.
- **Keying a label plugin's store by the action digest of its module instead of the module's sha256**, so no plugin build is needed before execution: the store install would then have to wait on a scheduler node, and two builds of a module that differ in bytes would share a store key; a larger change for the same result.
- **Merging the plugin build into the requested build's action graph:** the plugin build is a separate analysis with its own unresolved stores; the shared record gives the same single execution with the nested build kept as it is.
- **Pausing analysis to build a plugin when it first meets a store** (the option the superseded record left open): the key is not needed during analysis, so building after analysis is simpler and builds all requested plugins in one nested build.

## Consequences

- A label plugin that cannot build fails only a build that requests a store it serves, no longer every build of the workspace.
- `plugins-publish` builds at each tag's own commit, so its timeout (25 minutes) cannot come down until the plugins have releases cut after this change (HM-294).
- The first action of a build that requests a deferred store waits for the nested plugin build; before, the whole analysis did.

## Links

- Regent issues HM-282, HM-283 and HM-294 (parent HM-199); release runs 48673350776 and 48684643392; PR #175.
- `apps/sindri/src/engine/invocation.zig`, `apps/sindri/src/engine/pipeline.zig` (`buildRequestedLabelPlugins`), `apps/sindri/src/engine/toolchains.zig` (`Set.registerStore`, `Set.resolveLabelPlugin`), `apps/sindri/src/engine/scheduler.zig` (`executeOne`), `apps/sindri/bench/fixture.ts`.
