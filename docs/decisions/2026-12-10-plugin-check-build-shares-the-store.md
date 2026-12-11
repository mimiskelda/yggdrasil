# The plugin check build re-executes in the first build's store

- Status: Accepted
- Date: 2026-12-10
- Supersedes: [0222](0222-pinned-sync-resolver-modules.md) (its two builds in fresh stores with no remote cache), [2026-12-10-plugin-assets-planned-from-releases](2026-12-10-plugin-assets-planned-from-releases.md) (its two fresh-store builds and 45-minute timeout)

## Context

0222 requires every published plugin module to be built twice, and published only if the two builds give identical bytes. It did this with two builds in fresh stores and no remote cache. Run 48679796659 published the four plugin releases of eacfb76 that way, and `plugins-publish` took 20m45s: 10m50s for the first build and 9m25s for the second. Each build downloaded the toolchains, fetched the plugin stores, compiled the rules, and ran `//libs/zig/curl:zig-cache` and the `:wasm` genrules from nothing. The job had no Draupnir token, although every check run on `main` writes those actions to Draupnir.

The second build exists to check reproducibility. If it is a cache hit of the first, it checks nothing. Sindri has no way to re-execute chosen actions while it reads the cache for the rest (follow-up HM-283). It does have `--ci`, which never reads the local action cache, so a `--ci` build with no remote cache re-executes every action. Toolchains, fetched stores and compiled rules live in the store, not in the action cache, so that build still reuses them.

## Decision

- `plugins-publish` uses one store, `$RUNNER_TEMP/plugins-store`, for both builds.
- The first build reads and writes Draupnir (`DRAUPNIR_TOKEN_CI_MAIN`, instance `yggdrasil`) when the token is set. Its module may then be a result that another run on `main` executed.
- The check build runs in the same store with `--ci`, with the remote cache variables unset and `sindri-out` removed. It must report `0 cached`, or the job fails. Every action runs here, on this runner, so two executions are compared: this one and the first build's (local or from Draupnir).
- The timeout is 30 minutes. It is to be lowered to fit the measured run (PR description and completion notice of HM-281).
- `pipeline-release.yaml` has a `rebuild-plugins` dispatch input. With it, the plan takes every plugin release at its manifest version. The job then rebuilds each module at its tag and checks it against the published one: an identical module is left alone, and a different one fails the job.

## Alternatives rejected

- **Two fresh stores with no remote cache (0222):** they pay twice for toolchains, stores and rule compiles, which are not what is being checked.
- **Both builds with the remote cache:** the check build would be a cache hit of the first and would check nothing.
- **Re-executing only the `:wasm` actions:** the engine cannot do it yet (HM-283). Building it here would widen a release fix into a Sindri feature.
- **Calling `zig build` outside Sindri for the check:** it would copy the genrule's command and check a different build than the one published.

## Consequences

- The check build still re-executes `zig-cache` (twice, HM-282) along with the genrules. That is most of its time until HM-283 and HM-282 land.
- When Draupnir holds the module, the bytes compared come from two different runners, which checks more than two builds on one runner did.
- Without the token the first build runs everything locally. The check stays honest, and the job is only slower.

## Links

- Runs 48673350776 and 48679796659; HM-281, HM-282, HM-283.
- `.github/workflows/pipeline-release.yaml`, `.github/actions/plugins/plugins.mjs`, `apps/sindri/src/engine/pipeline.zig` (`skip_local_action_cache`).
